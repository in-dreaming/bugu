//! Internal, finite direct-Render readiness reconstruction. This is not a
//! public concurrent recording profile or arbitrary lifecycle replay.
const std = @import("std");
const f = @import("sme-readiness-causal-fixture");
const rt = f.rt;
const t = std.testing;
const a = t.allocator;
const capture_control = @import("sme-capture-handoff-control");

test "readiness causal authored Planner forecast defers then real Opus PCM schedules a hard cut" {
    const run = try f.Fixture.create(.{});
    defer _ = run.finish() catch unreachable;
    const ticket = try run.owner.submitV1(run.bank_ref.?, .{ .set_state = .{ .state = f.target_state } });
    _ = ticket;
    try run.pump();
    const forecast = run.owner.generation.?.scratch_plan.?;
    try t.expect(run.owner.pending == null and run.owner.preparing != null);
    try t.expect(forecast.requires_pcm_recheck);
    try t.expectEqual(@as(u64, 1), forecast.score.readiness_penalty);
    try t.expectEqual(@as(u64, 192768), forecast.execute_frame);
    const provisional_id = forecast.plan_id;
    try t.expect(run.owner.preparing.?.plan_id > provisional_id);
    try run.workerDrain();
    try run.pump();
    const actual = run.owner.generation.?.scratch_plan.?;
    try t.expect(run.owner.pending != null and run.owner.preparing == null);
    try t.expect(!actual.requires_pcm_recheck);
    try t.expectEqual(@as(u64, 768), actual.execute_frame);
    try t.expect(actual.plan_id > provisional_id);
    var pcm: [f.samples]f32 = undefined;
    for (0..(f.final_frame - f.prelude_frames) / f.quantum) |i| run.renderer.render(pcm[i * f.quantum * 2 ..][0 .. f.quantum * 2], f.quantum, 2);
    var audible = false;
    for (pcm[(768 - f.prelude_frames) * 2 ..]) |value| audible = audible or value != 0;
    try t.expect(audible);
}

const w = rt.readiness_witness;
const cw = rt.control_frontier_witness;
const sw = rt.stream_acceptance_witness;
const rw = rt.render_causal_witness;
const o = w.observation;
const interval: u64 = 26261021;
const max_queries = 8;
const WorkerCut = enum { queued, running, completed, unblocked };
const RenderCut = enum { before_pcm_release, after_control };
const Cut = struct { worker: WorkerCut, render: RenderCut };
const ScanConstraint = struct { key: o.QueryKey, scanned: u16, states: [64]u8 };
/// The reconstruction interface cannot address any expected decision, computed
/// projection, prepared command, schedule hash, receipt or PCM sample.
const Driving = struct {
    manifest: w.Manifest,
    render: RenderCut,
    scans: [max_queries]ScanConstraint = undefined,
    measurements: [max_queries]w.MeasurementFact = undefined,
    count: usize = 0,
};
const Evidence = struct {
    reads: [w.slot_capacity]w.Event = undefined,
    read_count: usize = 0,
    terminal: ?w.Terminal = null,
    frontier: [cw.slot_capacity]cw.Event = undefined,
    frontier_count: usize = 0,
    frontier_terminal: cw.Terminal = undefined,
    acceptance: [sw.slot_capacity]sw.Event = undefined,
    acceptance_count: usize = 0,
    acceptance_terminal: sw.Terminal = undefined,
    render: [1024]rw.Event = undefined,
    render_count: usize = 0,
    render_terminal: rw.Terminal = undefined,
};
const PlanOutput = struct {
    id: u64,
    execute: u64,
    recheck: bool,
    penalty: u64,
    digest: [32]u8,
};
const Outputs = struct {
    provisional: PlanOutput = undefined,
    final: PlanOutput = undefined,
    next_after_provisional: u64 = 0,
    next_after_final: u64 = 0,
    schedule_hash: [32]u8 = undefined,
    commands: [2]rt.scheduler.CommandIdentity = undefined,
    sequences: [2]u64 = undefined,
    receipt: rt.ScheduleResult = undefined,
    pcm: [f.samples]f32 = undefined,
    pcm_count: usize = f.samples,
    cleanup: f.Cleanup = undefined,
    // Genuine run-local provenance, expressly excluded from equality oracle.
    worker_elapsed: [2]u64 = @splat(0),
    local_rate: ?u64 = null,
    source_reads: usize = 0,
    delayed_reads: usize = 0,
};
const Capture = struct { evidence: Evidence = .{}, outputs: Outputs = .{}, handoff: ?*HandoffCapture = null };
fn require(ok: bool) !void {
    if (!ok) return error.InvalidEvidence;
}
fn hashValue(h: *std.crypto.hash.sha2.Sha256, value: anytype) void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .int => {
            var bytes: [@sizeOf(T)]u8 = undefined;
            std.mem.writeInt(T, &bytes, value, .little);
            h.update(&bytes);
        },
        .bool => h.update(&.{@intFromBool(value)}),
        .@"enum" => hashValue(h, @intFromEnum(value)),
        .optional => {
            hashValue(h, value != null);
            if (value) |inner| hashValue(h, inner);
        },
        .@"struct" => inline for (std.meta.fields(T)) |field| hashValue(h, @field(value, field.name)),
        .array => for (value) |item| hashValue(h, item),
        else => @compileError("canonical plan scalar"),
    }
}
fn planOutput(plan: *const f.planner.TransitionPlan) PlanOutput {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    inline for (std.meta.fields(f.planner.TransitionPlan)) |field| {
        if (comptime !std.mem.eql(u8, field.name, "phases") and !std.mem.eql(u8, field.name, "required_chunks") and !std.mem.eql(u8, field.name, "readiness")) hashValue(&h, @field(plan.*, field.name));
    }
    hashValue(&h, plan.phases.count);
    for (plan.phases.slice()) |phase| hashValue(&h, phase);
    hashValue(&h, plan.required_chunks.count);
    for (plan.required_chunks.slice()) |chunk| hashValue(&h, chunk);
    for (plan.readiness[0..plan.readiness_count]) |reference| hashValue(&h, reference);
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return .{ .id = plan.plan_id, .execute = plan.execute_frame, .recheck = plan.requires_pcm_recheck, .penalty = plan.score.readiness_penalty, .digest = digest };
}
const Attached = struct {
    readiness: *w.Bridge,
    frontier: *cw.Bridge,
    acceptance: *sw.Bridge,
    render: *rw.Bridge,
    qs: w.Session,
    cs: cw.Session,
    ss: sw.Session,
    rs: rw.Session,
    fn init(run: *f.Fixture, source: ?o.MeasurementSource) !Attached {
        return initAcquisitions(run, source, false);
    }
    fn initAcquisitions(run: *f.Fixture, source: ?o.MeasurementSource, acquisitions: bool) !Attached {
        return initModes(run, source, acquisitions, acquisitions);
    }
    fn initModes(run: *f.Fixture, source: ?o.MeasurementSource, acquisitions: bool, terminal_invalidations: bool) !Attached {
        return initInterval(run, source, acquisitions, terminal_invalidations, false, interval);
    }
    fn initInterval(run: *f.Fixture, source: ?o.MeasurementSource, acquisitions: bool, terminal_invalidations: bool, reconciliation: bool, interval_id: u64) !Attached {
        return initConfigured(run, source, acquisitions, terminal_invalidations, reconciliation, interval_id, null);
    }
    fn initContinuous(run: *f.Fixture, source: ?o.MeasurementSource, session: capture_control.Session) !Attached {
        return initConfigured(run, source, true, true, true, session.descriptor.interval_id, session);
    }
    fn initConfigured(run: *f.Fixture, source: ?o.MeasurementSource, acquisitions: bool, terminal_invalidations: bool, reconciliation: bool, interval_id: u64, continuous: ?capture_control.Session) !Attached {
        errdefer if (continuous) |session| capture_control.fail(session, .invalid_state) catch {};
        const qb = try a.create(w.Bridge);
        errdefer a.destroy(qb);
        qb.* = .{};
        const cb = try a.create(cw.Bridge);
        errdefer a.destroy(cb);
        cb.* = .{};
        const sb = try a.create(sw.Bridge);
        errdefer a.destroy(sb);
        sb.* = .{};
        const rb = try a.create(rw.Bridge);
        errdefer a.destroy(rb);
        rb.* = .{};
        if (continuous) |session| {
            try qb.configureContinuous(session);
            try cb.configureContinuous(session);
            try sb.configureContinuous(session);
            try rb.configureContinuous(session);
        }
        rb.capture_terminal_invalidations = terminal_invalidations;
        rb.capture_reconciliation = reconciliation;
        qb.test_measurement_source = source;
        qb.capture_acquisitions = acquisitions;
        qb.capture_reconciliation = reconciliation;
        const cs = try run.control.attachControlFrontierWitness(cb, interval_id);
        errdefer {
            run.control.closeControlFrontierWitness(cs) catch unreachable;
            while ((cb.pop(cs) catch unreachable) != null) {}
            run.control.detachControlFrontierWitness(cs) catch unreachable;
        }
        const ss = try run.control.attachStreamAcceptanceWitness(sb, interval_id);
        errdefer {
            run.control.closeStreamAcceptanceWitness(ss) catch unreachable;
            while ((sb.pop(ss) catch unreachable) != null) {}
            run.control.detachStreamAcceptanceWitness(ss) catch unreachable;
        }
        const token = try run.renderer.acquireDeviceQuiescence();
        defer run.renderer.releaseDeviceQuiescence(token) catch unreachable;
        const rs = try run.renderer.attachRenderCausalWitness(rb, token, interval_id);
        errdefer {
            run.renderer.closeRenderCausalWitness(token, rs) catch unreachable;
            while ((rb.pop(rs) catch unreachable) != null) {}
            run.renderer.detachRenderCausalWitness(token, rs) catch unreachable;
        }
        const qs = try run.control.attachReadinessWitness(qb, run.renderer, token, interval_id);
        return .{ .readiness = qb, .frontier = cb, .acceptance = sb, .render = rb, .qs = qs, .cs = cs, .ss = ss, .rs = rs };
    }
    fn drainRender(self: *Attached, e: anytype) !void {
        while (try self.render.pop(self.rs)) |event| {
            if (e.render_count == e.render.len) return error.EvidenceCapacity;
            e.render[e.render_count] = event;
            e.render_count += 1;
        }
    }
    fn drainControl(self: *Attached, e: anytype) !void {
        while (try self.readiness.pop(self.qs)) |event| {
            if (e.read_count == e.reads.len) return error.EvidenceCapacity;
            e.reads[e.read_count] = event;
            e.read_count += 1;
        }
        while (try self.frontier.pop(self.cs)) |event| {
            if (e.frontier_count == e.frontier.len) return error.EvidenceCapacity;
            e.frontier[e.frontier_count] = event;
            e.frontier_count += 1;
        }
        while (try self.acceptance.pop(self.ss)) |event| {
            if (e.acceptance_count == e.acceptance.len) return error.EvidenceCapacity;
            e.acceptance[e.acceptance_count] = event;
            e.acceptance_count += 1;
        }
    }
    fn close(self: *Attached, run: *f.Fixture, e: anytype) !void {
        const token = try run.renderer.acquireDeviceQuiescence();
        defer run.renderer.releaseDeviceQuiescence(token) catch unreachable;
        try run.control.closeReadinessWitness(self.qs, run.renderer, token);
        while (try self.readiness.pop(self.qs)) |event| {
            if (e.read_count == e.reads.len) return error.EvidenceCapacity;
            e.reads[e.read_count] = event;
            e.read_count += 1;
        }
        e.terminal = (try self.readiness.terminal(self.qs)).?;
        try run.control.detachReadinessWitness(self.qs);
        try run.renderer.closeRenderCausalWitness(token, self.rs);
        try run.control.closeControlFrontierWitness(self.cs);
        try run.control.closeStreamAcceptanceWitness(self.ss);
        while (try self.frontier.pop(self.cs)) |event| {
            if (e.frontier_count == e.frontier.len) return error.EvidenceCapacity;
            e.frontier[e.frontier_count] = event;
            e.frontier_count += 1;
        }
        while (try self.acceptance.pop(self.ss)) |event| {
            if (e.acceptance_count == e.acceptance.len) return error.EvidenceCapacity;
            e.acceptance[e.acceptance_count] = event;
            e.acceptance_count += 1;
        }
        try self.drainRender(e);
        e.frontier_terminal = (try self.frontier.terminal(self.cs)).?;
        e.acceptance_terminal = (try self.acceptance.terminal(self.ss)).?;
        e.render_terminal = (try self.render.terminal(self.rs)).?;
        try run.renderer.detachRenderCausalWitness(token, self.rs);
        try run.control.detachControlFrontierWitness(self.cs);
        try run.control.detachStreamAcceptanceWitness(self.ss);
        a.destroy(self.readiness);
        a.destroy(self.frontier);
        a.destroy(self.acceptance);
        a.destroy(self.render);
    }
};

/// Bounded real producer barriers, with an abort that releases every waiter.
/// The test Worker hook is before the real begin clock, so its barrier does
/// not manufacture, suppress, normalize or replace measured decode latency.
const Interleave = struct {
    run: *f.Fixture,
    cut: Cut,
    input: ?*const Driving,
    output: []f32,
    abort: std.atomic.Value(bool) = .init(false),
    permit_start: std.atomic.Value(u32) = .init(0),
    permit_finish: std.atomic.Value(u32) = .init(0),
    running: std.atomic.Value(u32) = .init(0),
    completed: std.atomic.Value(u32) = .init(0),
    worker_done: std.atomic.Value(bool) = .init(false),
    worker_failure: ?anyerror = null,
    render_start: std.atomic.Value(bool) = .init(false),
    render_held: std.atomic.Value(bool) = .init(false),
    render_release: std.atomic.Value(bool) = .init(false),
    render_done: std.atomic.Value(bool) = .init(false),
    first_query: bool = true,
    query_index: usize = 0,
    current_query: usize = 0,
    first_publication: bool = true,
    failure: ?anyerror = null,
    fn wait(self: *Interleave, comptime field: []const u8, target: anytype) bool {
        const start = std.Io.Clock.awake.now(t.io);
        while (@field(self, field).load(.acquire) < target) {
            if (self.abort.load(.acquire)) return false;
            if (start.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 5 * std.time.ns_per_s) {
                self.abort.store(true, .release);
                return false;
            }
            std.atomic.spinLoopHint();
        }
        return true;
    }
    fn waitFlag(self: *Interleave, comptime field: []const u8) bool {
        const start = std.Io.Clock.awake.now(t.io);
        while (!@field(self, field).load(.acquire)) {
            if (self.abort.load(.acquire)) return false;
            if (start.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 5 * std.time.ns_per_s) {
                self.abort.store(true, .release);
                return false;
            }
            std.atomic.spinLoopHint();
        }
        return true;
    }
    fn workerHook(raw: *anyopaque, _: u64) void {
        const self: *Interleave = @ptrCast(@alignCast(raw));
        const number = self.running.fetchAdd(1, .acq_rel) + 1;
        _ = self.wait("permit_finish", number);
    }
    fn workerMain(self: *Interleave) void {
        defer self.worker_done.store(true, .release);
        for (0..2) |i| {
            if (!self.wait("permit_start", @as(u32, @intCast(i + 1)))) return;
            const worked = self.run.workerOne() catch |err| {
                self.worker_failure = err;
                self.abort.store(true, .release);
                return;
            };
            if (!worked) {
                self.worker_failure = error.MissingWorkerJob;
                self.abort.store(true, .release);
                return;
            }
            self.completed.store(@intCast(i + 1), .release);
        }
    }
    fn finishWorkers(self: *Interleave) void {
        self.permit_start.store(2, .release);
        self.permit_finish.store(2, .release);
        _ = self.waitFlag("worker_done");
    }
    fn musicHook(raw: *anyopaque, stage: f.music.MusicRuntime.TickStage) void {
        const self: *Interleave = @ptrCast(@alignCast(raw));
        if (stage != .before_stream_readiness or !self.first_query) return;
        self.first_query = false;
        if (self.input != null) return;
        switch (self.cut.worker) {
            .queued => {},
            .running => {
                self.permit_start.store(1, .release);
                _ = self.wait("running", @as(u32, 1));
            },
            .completed => self.finishWorkers(),
            .unblocked => {
                self.permit_start.store(2, .release);
                self.permit_finish.store(2, .release);
            },
        }
    }
    fn satisfy(self: *Interleave, slot: usize, desired: f.streaming.stream.observation.JobState) bool {
        // These are harness validation loads at a stopped Control read site;
        // production capture still copies each operational load exactly once.
        for (0..3) |_| {
            const actual = self.run.service.jobs[slot].state.load(.acquire);
            if (actual == desired) return true;
            if (desired == .free or desired == .queued or actual == .completed) return false;
            const started = self.running.load(.acquire);
            const completed = self.completed.load(.acquire);
            if (started == completed) {
                if (started >= 2) return false;
                self.permit_start.store(started + 1, .release);
                if (!self.wait("running", started + 1)) return false;
            }
            if (self.run.service.jobs[slot].state.load(.acquire) == desired) return true;
            const active = self.running.load(.acquire);
            self.permit_finish.store(active, .release);
            if (!self.wait("completed", active)) return false;
        }
        return self.run.service.jobs[slot].state.load(.acquire) == desired;
    }
    fn readHook(raw: *anyopaque, stage: o.ReadStage, value: u64) void {
        const self: *Interleave = @ptrCast(@alignCast(raw));
        const input = self.input orelse return;
        if (stage == .after_outer_before) {
            self.current_query = self.query_index;
            self.query_index += 1;
        }
        if (stage != .before_job_state) return;
        if (self.current_query >= input.count or value >= input.scans[self.current_query].scanned) {
            self.failure = error.InvalidEvidence;
            self.abort.store(true, .release);
            return;
        }
        const scan = input.scans[self.current_query];
        const slot: usize = @intCast(value);
        const state: f.streaming.stream.observation.JobState = @enumFromInt((scan.states[slot / 4] >> @as(u3, @intCast((slot % 4) * 2))) & 3);
        if (!self.satisfy(slot, state)) {
            self.failure = error.ImpossibleEligibility;
            self.abort.store(true, .release);
        }
    }
    fn publicationHook(raw: *anyopaque, stage: f.streaming.stream.PublicationStage, _: u64) void {
        const self: *Interleave = @ptrCast(@alignCast(raw));
        if (stage != .before_publication_release or !self.first_publication or self.cut.render != .before_pcm_release) return;
        self.first_publication = false;
        // Control collection has finished. Render acquires the old publication
        // frontier and stops before its span. All unrelated preparation reads
        // then occur while Render is stopped at this real boundary.
        self.render_start.store(true, .release);
        _ = self.waitFlag("render_held");
    }
    fn scheduleHook(raw: *anyopaque, stage: rt.scheduler.GateStage) void {
        const self: *Interleave = @ptrCast(@alignCast(raw));
        if (stage != .before_span or self.render_held.load(.acquire)) return;
        self.render_held.store(true, .release);
        _ = self.waitFlag("render_release");
    }
    fn renderMain(self: *Interleave) void {
        defer self.render_done.store(true, .release);
        if (!self.waitFlag("render_start")) return;
        self.run.renderer.render(self.output[0 .. f.quantum * 2], f.quantum, 2);
    }
};

fn execute(cut: Cut, setup: f.Setup, input: ?*const Driving) !*Capture {
    return executeChain(cut, setup, input, null);
}
fn executeChain(cut: Cut, setup: f.Setup, input: ?*const Driving, chain: ?HandoffRequest) !*Capture {
    if (chain) |request| try validateHandoffRequest(request);
    if (input) |drive| try require(drive.count <= drive.scans.len and drive.count <= drive.measurements.len);
    const run = try f.Fixture.create(setup);
    var finished = false;
    defer if (!finished) {
        _ = run.finish() catch unreachable;
    };
    const result = try a.create(Capture);
    errdefer a.destroy(result);
    result.* = .{};
    @memset(&result.outputs.pcm, 0);
    var tape: w.MeasurementTape = .{ .facts = if (input) |value| value.measurements[0..value.count] else &.{} };
    var attached = try Attached.init(run, if (input != null) tape.source() else null);
    var is_attached = true;
    defer if (is_attached) attached.close(run, &result.evidence) catch unreachable;
    if (input) |drive| try validateFreshBinding(drive.manifest, attached.readiness.manifest);

    var context: Interleave = .{ .run = run, .cut = cut, .input = input, .output = &result.outputs.pcm };
    run.service.test_worker_hook = .{ .context = &context, .call = Interleave.workerHook };
    run.service.test_readiness_hook = .{ .context = &context, .call = Interleave.readHook };
    run.owner.test_tick_hook = .{ .context = &context, .call = Interleave.musicHook };
    const worker = try std.Thread.spawn(.{}, Interleave.workerMain, .{&context});
    var worker_joined = false;
    defer if (!worker_joined) {
        context.abort.store(true, .release);
        worker.join();
    };
    _ = try run.owner.submitV1(run.bank_ref.?, .{ .set_state = .{ .state = f.target_state } });
    try run.pump();
    result.outputs.provisional = planOutput(run.owner.generation.?.scratch_plan.?);
    result.outputs.next_after_provisional = run.owner.next_plan_id;
    try t.expect(run.owner.pending == null and run.owner.preparing != null);
    try t.expect(result.outputs.provisional.recheck and result.outputs.provisional.penalty == 1);
    try t.expectEqual(@as(u64, 192768), result.outputs.provisional.execute);
    try t.expect(run.owner.preparing.?.plan_id > result.outputs.provisional.id);
    context.finishWorkers();
    worker.join();
    worker_joined = true;
    run.service.test_worker_hook = null;
    if (context.worker_failure) |err| return err;
    if (context.failure) |err| return err;
    if (context.abort.load(.acquire)) return error.InterleaveTimeout;
    var elapsed_count: usize = 0;
    for (run.service.jobs) |*job| if (job.state.load(.acquire) == .completed) {
        if (elapsed_count == 2) return error.UnexpectedWorkerJob;
        result.outputs.worker_elapsed[elapsed_count] = job.elapsed_ns;
        try t.expect(job.elapsed_ns > 0);
        elapsed_count += 1;
    };
    try t.expectEqual(@as(usize, 2), elapsed_count);
    var renderer: ?std.Thread = null;
    var renderer_joined = false;
    defer if (renderer != null and !renderer_joined) {
        context.abort.store(true, .release);
        renderer.?.join();
    };
    if (cut.render == .before_pcm_release) {
        run.service.test_publication_hook = .{ .context = &context, .call = Interleave.publicationHook };
        run.control.scheduled.test_hook = .{ .context = &context, .call = Interleave.scheduleHook };
        renderer = try std.Thread.spawn(.{}, Interleave.renderMain, .{&context});
    }
    try run.pump();
    result.outputs.final = planOutput(run.owner.generation.?.scratch_plan.?);
    result.outputs.next_after_final = run.owner.next_plan_id;
    try t.expect(run.owner.pending != null and run.owner.preparing == null);
    try t.expect(!result.outputs.final.recheck and result.outputs.final.penalty == 0);
    try t.expectEqual(@as(u64, 768), result.outputs.final.execute);
    try t.expect(result.outputs.final.id > result.outputs.provisional.id);
    const block_handle = run.owner.pending.?.block;
    const block = &run.control.scheduled.slots[block_handle.index].block;
    try t.expectEqual(@as(u16, 2), block.count);
    result.outputs.schedule_hash = block.content_hash;
    for (block.commands[0..2], 0..) |command, i| {
        result.outputs.commands[i] = command.identity;
        result.outputs.sequences[i] = command.sequence;
    }
    if (renderer) |thread| {
        context.render_release.store(true, .release);
        thread.join();
        renderer_joined = true;
        try t.expect(context.render_held.load(.acquire) and context.render_done.load(.acquire));
    }
    run.service.test_publication_hook = null;
    run.control.scheduled.test_hook = null;
    run.owner.test_tick_hook = null;
    run.service.test_readiness_hook = null;
    if (context.failure) |err| return err;
    if (context.abort.load(.acquire)) return error.InterleaveTimeout;
    if (input != null) {
        try tape.finish();
        try t.expectEqual(input.?.count, context.query_index);
    }
    try attached.drainRender(&result.evidence);
    const first: usize = if (cut.render == .before_pcm_release) 1 else 0;
    const render_end = if (chain != null) handoff_frame else f.final_frame;
    result.outputs.pcm_count = @intCast((render_end - f.prelude_frames) * 2);
    for (first..(render_end - f.prelude_frames) / f.quantum) |i| {
        run.renderer.render(result.outputs.pcm[i * f.quantum * 2 ..][0 .. f.quantum * 2], f.quantum, 2);
        try attached.drainRender(&result.evidence);
    }
    if (chain == null) {
        // Legacy receipt acquisition remains outside all overlapping phases.
        result.outputs.receipt = (try run.control.scheduleResult(block_handle)) orelse return error.MissingScheduleReceipt;
        try t.expectEqual(@as(u16, 2), result.outputs.receipt.count);
        var audible = false;
        for (result.outputs.pcm[(768 - f.prelude_frames) * 2 ..]) |value| audible = audible or value != 0;
        try t.expect(audible);
    }
    result.outputs.local_rate = run.service.throughput.frames_per_second;
    result.outputs.source_reads = run.reads;
    result.outputs.delayed_reads = run.delayed_reads;
    try t.expect(!run.service.replay_mode and run.service.clock != null);
    try attached.close(run, &result.evidence);
    is_attached = false;
    if (chain) |request| {
        result.handoff = try executeHandoff(run, &result.evidence, request);
        result.outputs.receipt = result.handoff.?.first_receipt;
    }
    errdefer if (result.handoff) |suffix| a.destroy(suffix);
    result.outputs.cleanup = try run.finish();
    finished = true;
    return result;
}

fn peerEqual(event: anytype, peer: w.Peer) bool {
    return event.incarnation == peer.incarnation and event.generation == peer.generation and event.owner_identity == peer.owner_identity and event.interval_id == peer.interval_id;
}
fn validateManifestJoin(e: anytype) !void {
    const terminal = e.terminal orelse return error.InvalidEvidence;
    const m = terminal.manifest;
    const r = e.render_terminal.manifest;
    inline for (.{ "interval_id", "renderer_identity", "music_handle_incarnation", "music_context", "transport_epoch", "asset_generation", "initial_frame", "initial_gate", "initial_call_sequence" }) |field| try require(std.meta.eql(@field(m, field), @field(r, field)));
    try require(std.meta.eql(m.control_frontier, r.control_frontier) and std.meta.eql(m.stream_acceptance, r.stream_acceptance));
    try require(e.render_terminal.incarnation == m.render_incarnation and e.render_terminal.generation == m.render_generation);
}
fn validateFreshBinding(old: w.Manifest, fresh: w.Manifest) !void {
    // A Music incarnation is scoped to its verified renderer/Control owner,
    // never a global ID. This binds the old owner tuple to the independently
    // constructed new tuple; neither owner nor handle is restored or reused.
    try require(old.renderer_identity != 0 and fresh.renderer_identity != 0 and old.renderer_identity != fresh.renderer_identity);
    try require(old.control_frontier.owner_identity != fresh.control_frontier.owner_identity and old.stream_acceptance.owner_identity != fresh.stream_acceptance.owner_identity);
    try require(old.control_frontier.incarnation != fresh.control_frontier.incarnation and old.stream_acceptance.incarnation != fresh.stream_acceptance.incarnation and old.render_incarnation != fresh.render_incarnation);
    try require(old.music_handle_incarnation != 0 and fresh.music_handle_incarnation != 0);
    inline for (.{ "interval_id", "bank_hash", "profile_hash", "music_context", "transport_epoch", "asset_generation", "initial_frame", "initial_gate", "initial_call_sequence", "initial_observation_sequence" }) |field| try require(std.meta.eql(@field(old, field), @field(fresh, field)));
}
fn derive(e: *const Evidence) !Driving {
    return derivePrefix(e, f.final_frame);
}
fn derivePrefix(e: *const Evidence, final_frame: u64) !Driving {
    try require(e.read_count <= e.reads.len and e.frontier_count <= e.frontier.len and e.acceptance_count <= e.acceptance.len and e.render_count <= e.render.len);
    try validateManifestJoin(e);
    const terminal = e.terminal orelse return error.InvalidEvidence;
    const m = terminal.manifest;
    try require(!terminal.incomplete and terminal.failure == .none and terminal.dropped_events == 0);
    try require(terminal.events_attempted == e.read_count and terminal.events_published == e.read_count);
    try require(terminal.ticks_opened == 2 and terminal.ticks_closed == 2);
    try require(m.interval_id == interval and m.initial_frame == f.prelude_frames);
    try require(std.mem.eql(u8, &m.profile_hash, &f.streaming.release_profile.hash()));
    const gate_delta = std.math.sub(u64, terminal.final_gate, m.initial_gate) catch return error.InvalidEvidence;
    try require(terminal.final_frame == final_frame and gate_delta == (final_frame - f.prelude_frames) / f.quantum);
    const observation_delta = std.math.mul(u64, gate_delta, 2) catch return error.InvalidEvidence;
    const observation_end = std.math.add(u64, m.initial_observation_sequence, observation_delta) catch return error.InvalidEvidence;
    try require(terminal.final_observation_sequence == observation_end);
    try require(!e.frontier_terminal.incomplete and !e.acceptance_terminal.incomplete and !e.render_terminal.incomplete);
    try require(peerEqual(e.frontier_terminal, m.control_frontier) and peerEqual(e.acceptance_terminal, m.stream_acceptance));
    try require(e.frontier_terminal.events_published == e.frontier_count and e.acceptance_terminal.events_published == e.acceptance_count);
    try require(e.render_terminal.events_published == e.render_count and e.render_terminal.incarnation == m.render_incarnation and e.render_terminal.generation == m.render_generation);
    try require(e.render_terminal.manifest.renderer_identity == m.renderer_identity and e.render_terminal.final_frame == terminal.final_frame and e.render_terminal.final_gate == terminal.final_gate);
    try require(std.meta.eql(e.render_terminal.manifest.control_frontier, m.control_frontier) and std.meta.eql(e.render_terminal.manifest.stream_acceptance, m.stream_acceptance));
    for (e.frontier[0..e.frontier_count], 0..) |event, i| try require(event.sequence == i + 1 and peerEqual(event, m.control_frontier));
    for (e.acceptance[0..e.acceptance_count], 0..) |event, i| try require(event.sequence == i + 1 and peerEqual(event, m.stream_acceptance));
    var publications: [2]f.streaming.visibility.Descriptor = undefined;
    var publication_count: usize = 0;
    for (e.acceptance[0..e.acceptance_count]) |event| if (event.acceptance) |accepted| {
        try require(accepted.representation_complete and accepted.scanned == f.streaming.release_profile.job_capacity);
        if (accepted.publication) |publication| {
            if (publication_count == 2) return error.UnsupportedCut;
            try require(accepted.selected != null and accepted.effects.job_released and accepted.effects.pcm_published);
            try require(publication.worker_job == accepted.selected.?.descriptor.job);
            publications[publication_count] = publication;
            publication_count += 1;
        }
    };
    try require(publication_count == 2);
    const second_publication = std.math.add(u64, publications[0].publication_ordinal, 1) catch return error.InvalidEvidence;
    try require(publications[1].publication_ordinal == second_publication);
    try require(e.render_terminal.manifest.initial_frame == m.initial_frame and e.render_terminal.manifest.initial_gate == m.initial_gate and e.render_terminal.manifest.initial_call_sequence == m.initial_call_sequence);
    var first_frontier: ?u64 = null;
    var gates: usize = 0;
    var calls: u64 = 0;
    var call_open = false;
    var call_sequence: u64 = m.initial_call_sequence;
    for (e.render[0..e.render_count], 0..) |event, i| {
        try require(event.sequence == i + 1 and event.incarnation == m.render_incarnation and event.generation == m.render_generation);
        if (event.payload == .call_begin) {
            try require(!call_open and event.payload.call_begin.valid and event.payload.call_begin.requested_frames == f.quantum and event.payload.call_begin.channels == 2);
            call_sequence = std.math.add(u64, call_sequence, 1) catch return error.InvalidEvidence;
            try require(event.render_call_sequence == call_sequence and event.frame == m.initial_frame + calls * f.quantum);
            call_open = true;
        } else {
            try require(call_open and event.render_call_sequence == call_sequence);
        }
        if (event.payload == .call_end) {
            try require(event.payload.call_end.completed and event.payload.call_end.error_code == 0 and event.payload.call_end.frame_end == m.initial_frame + (calls + 1) * f.quantum and event.frame == event.payload.call_end.frame_end);
            call_sequence = std.math.add(u64, call_sequence, 1) catch return error.InvalidEvidence;
            calls += 1;
            call_open = false;
        }
        if (event.payload == .frontier and first_frontier == null) first_frontier = event.payload.frontier.value;
        if (event.payload == .gate_end) {
            try require(event.payload.gate_end == m.initial_frame + (gates + 1) * f.quantum);
            gates += 1;
        }
    }
    try require(!call_open and calls == e.render_terminal.calls_opened and calls == e.render_terminal.calls_closed);
    const call_delta = std.math.mul(u64, calls, 2) catch return error.InvalidEvidence;
    const final_call = std.math.add(u64, m.initial_call_sequence, call_delta) catch return error.InvalidEvidence;
    try require(terminal.final_call_sequence == final_call and e.render_terminal.final_call_sequence == final_call and call_sequence == final_call);
    try require(gates == (final_frame - f.prelude_frames) / f.quantum);
    const first_head = first_frontier orelse return error.InvalidEvidence;
    const render_cut: RenderCut = if (publications[0].publication_ordinal != 0 and first_head == publications[0].publication_ordinal - 1) .before_pcm_release else if (first_head == publications[1].publication_ordinal) .after_control else return error.UnsupportedCut;
    var drive: Driving = .{ .manifest = m, .render = render_cut };
    const Inventory = struct { handle: f.streaming.Handle, descriptor: f.planner.trace.readiness.JobDescriptor, count: u32, ordinal: u64, tick: u64 };
    var inventory: [256]?Inventory = @splat(null);
    var tick_count: usize = 0;
    var tick: u64 = 0;
    var ordinal: u64 = 0;
    var awaiting_output: ?o.QueryKey = null;
    var enqueues: usize = 0;
    var last_job: u64 = 0;
    var folded: usize = 0;
    const mask = o.bit(.order) | o.bit(.outer_before) | o.bit(.stopped_first) | o.bit(.mode) | o.bit(.stopped_second) | o.bit(.sequence_before) | o.bit(.observation_frame) | o.bit(.consumed) | o.bit(.produced) | o.bit(.pending) | o.bit(.measurement) | o.bit(.failure) | o.bit(.cancel) | o.bit(.sequence_after) | o.bit(.outer_after);
    for (e.reads[0..e.read_count], 0..) |event, index| {
        try require(event.incarnation == terminal.incarnation and event.generation == terminal.generation and event.sequence == index + 1 and event.key.interval_id == interval);
        // Anchor numbers belong to their own Control producers. They are not
        // sorted together or interpreted as a global timestamp/order.
        try require(event.anchors.plan_sequence <= e.frontier_count and event.anchors.acceptance_sequence <= e.acceptance_count);
        if (event.anchors.plan_sequence != 0) try require(e.frontier[event.anchors.plan_sequence - 1].tick_serial == event.key.tick_serial);
        if (event.anchors.acceptance_sequence != 0) try require(e.acceptance[event.anchors.acceptance_sequence - 1].tick_serial == event.key.tick_serial);
        if (event.payload == .tick_open) {
            try require(awaiting_output == null and event.key.tick_serial > tick);
            tick = event.key.tick_serial;
            ordinal = 0;
            tick_count += 1;
            continue;
        }
        try require(event.key.tick_serial == tick);
        if (event.payload == .tick_close) {
            try require(event.payload.tick_close == 0 and awaiting_output == null);
            continue;
        }
        if (event.payload == .query_output) {
            try require(awaiting_output != null and std.meta.eql(awaiting_output.?, event.key));
            awaiting_output = null;
            continue; // Expected Facts/Projection are never consulted by driver.
        }
        if (event.payload == .throughput) {
            const fold = event.payload.throughput;
            try require(tick_count == 2 and fold.attempted and fold.elapsed_ns > 0 and fold.count == 1024);
            var actual: f.streaming.prefetch.Throughput = .{ .frames_per_second = fold.before.frames_per_second, .version = fold.before.version };
            try actual.observe(fold.count, fold.elapsed_ns);
            try require(actual.frames_per_second == fold.after.frames_per_second and actual.version == fold.after.version);
            folded += 1;
            continue;
        }
        try require(awaiting_output == null and event.key.attempt_ordinal == ordinal + 1);
        ordinal += 1;
        try require(event.key.position.accepted_control_frame == m.initial_frame and event.key.phase == @intFromEnum(cw.Phase.prepare));
        switch (event.payload) {
            .supply => |supply| {
                try require(supply.error_code == 0);
                const availability_mask = (if (supply.availability.sequence_before != null) o.bit(.availability_sequence) else 0) |
                    (if (supply.availability.frame != null) o.bit(.availability_frame) else 0) |
                    (if (supply.availability.consumed != null) o.bit(.availability_consumed) else 0) |
                    (if (supply.availability.produced != null) o.bit(.availability_produced) else 0) |
                    (if (supply.availability.sequence_after != null) o.bit(.availability_after) else 0);
                if (supply.kind == .prefetch) {
                    try require(supply.parent_attempt == 0 and supply.reached == availability_mask and supply.availability.sequence_before != null);
                } else {
                    const request_mask = o.bit(.request_cancel) | o.bit(.request_stopped) | o.bit(.request_failed) | o.bit(.request_pending);
                    try require(supply.reached == (availability_mask | request_mask | (if (supply.pending_job == null) o.bit(.request_ordinal) else 0)));
                    try require(!supply.cancel and !supply.stopped and supply.failure_code == 0 and !supply.invokes_request);
                    if (supply.parent_attempt != 0) {
                        try require(index != 0 and e.reads[index - 1].payload == .supply);
                        const parent = e.reads[index - 1];
                        try require(parent.key.attempt_ordinal == supply.parent_attempt and std.meta.eql(parent.key.handle, event.key.handle) and parent.payload.supply.kind == .prefetch and parent.payload.supply.invokes_request);
                    }
                }
                const av = supply.availability;
                if (av.sequence_before) |sequence| {
                    try require(sequence == m.initial_observation_sequence and av.sequence_after == sequence and av.frame == m.initial_frame);
                    try require(av.consumed != null and av.produced != null and av.produced.? >= av.consumed.? and av.available == av.produced.? - av.consumed.?);
                }
                if (supply.descriptor) |descriptor| {
                    const slot = supply.job_slot orelse return error.InvalidEvidence;
                    try require(slot < f.streaming.release_profile.job_capacity and descriptor.job > last_job and supply.result_job == descriptor.job and supply.count == 1024);
                    if (inventory[slot]) |prior| {
                        // Only the ordinary first-chunk completion -> second
                        // chunk request reuse is admitted; not arbitrary reuse.
                        try require(tick_count == 2 and prior.tick != tick and supply.ordinal == 1024);
                        var released = false;
                        for (e.acceptance[0..e.acceptance_count]) |accept_event| if (accept_event.tick_serial == tick) {
                            if (accept_event.acceptance) |accept| if (accept.selected) |selected| {
                                if (selected.slot == slot and selected.descriptor.job == prior.descriptor.job and accept.effects.job_released) released = true;
                            };
                        };
                        try require(released);
                    } else try require(tick_count == 1 and supply.ordinal == 0);
                    inventory[slot] = .{ .handle = event.key.handle, .descriptor = descriptor, .count = supply.count, .ordinal = supply.ordinal, .tick = tick };
                    last_job = descriptor.job;
                    enqueues += 1;
                }
            },
            .query_reads => |read| {
                if (drive.count == max_queries) return error.InvalidEvidence;
                try require(read.representation_complete and read.reached == mask and read.error_code == 0 and read.service_error == 0);
                try require(!read.replay_mode and read.attached and !read.stopped_first and !read.stopped_second and !read.cancel and read.failure_code == 0);
                try require(read.outer_before == m.initial_frame and read.outer_after == m.initial_frame and read.frame == m.initial_frame);
                try require(read.sequence_before == m.initial_observation_sequence and read.sequence_after == read.sequence_before);
                try require(read.order == event.key.position.input_order and read.configured == f.streaming.release_profile.job_capacity and read.scanned == read.configured);
                try require(read.consumed == 0 and read.produced == (if (tick_count == 1) @as(u64, 0) else 1024));
                const pending = read.pending_job orelse return error.InvalidEvidence;
                try require(pending < read.scanned and pending < read.configured and pending < f.streaming.release_profile.job_capacity and pending < inventory.len);
                const pending_inventory = inventory[pending] orelse return error.InvalidEvidence;
                try require(std.meta.eql(pending_inventory.handle, event.key.handle) and pending_inventory.count == read.pending_count and read.state(pending) != .free);
                var nonfree: usize = 0;
                for (0..read.scanned) |slot| if (read.state(slot) != .free) {
                    const item = inventory[slot] orelse return error.InvalidEvidence;
                    try require(item.tick == tick and item.count == 1024);
                    nonfree += 1;
                };
                try require(nonfree == 2);
                drive.scans[drive.count] = .{ .key = event.key, .scanned = read.scanned, .states = read.states };
                drive.measurements[drive.count] = .{ .key = event.key, .measurement = read.selected_measurement };
                drive.count += 1;
                awaiting_output = event.key;
            },
            else => return error.InvalidEvidence,
        }
    }
    try require(tick_count == 2 and drive.count == 4 and enqueues == 4 and folded == 2 and awaiting_output == null);
    return drive;
}

fn compareOutputs(expected: *const Outputs, actual: *const Outputs) !void {
    if (expected.receipt.count > expected.receipt.receipts.len or actual.receipt.count > actual.receipt.receipts.len) return error.OutputMismatch;
    if (!std.meta.eql(expected.provisional, actual.provisional) or !std.meta.eql(expected.final, actual.final) or expected.next_after_provisional != actual.next_after_provisional or expected.next_after_final != actual.next_after_final or !std.meta.eql(expected.schedule_hash, actual.schedule_hash) or !std.meta.eql(expected.commands, actual.commands) or !std.meta.eql(expected.sequences, actual.sequences) or !std.meta.eql(expected.cleanup, actual.cleanup)) return error.OutputMismatch;
    if (expected.receipt.count != actual.receipt.count or expected.receipt.disposition != actual.receipt.disposition or !std.meta.eql(expected.receipt.admission, actual.receipt.admission) or !std.meta.eql(expected.receipt.cancellation, actual.receipt.cancellation)) return error.OutputMismatch;
    for (expected.receipt.receipts[0..expected.receipt.count], actual.receipt.receipts[0..actual.receipt.count]) |x, y| if (!std.meta.eql(x, y)) return error.OutputMismatch;
    // The existing same-build f32LE policy compares every bit, including sign
    // of zero and every NaN payload. No epsilon, normalization or host endian
    // byte reinterpretation can hide a different rendered sample.
    if (expected.pcm_count > expected.pcm.len or actual.pcm_count > actual.pcm.len or expected.pcm_count != actual.pcm_count) return error.OutputMismatch;
    for (expected.pcm[0..expected.pcm_count], actual.pcm[0..actual.pcm_count]) |x, y| {
        var xb: [4]u8 = undefined;
        var yb: [4]u8 = undefined;
        std.mem.writeInt(u32, &xb, @bitCast(x), .little);
        std.mem.writeInt(u32, &yb, @bitCast(y), .little);
        if (!std.mem.eql(u8, &xb, &yb)) return error.OutputMismatch;
    }
}
fn compare(expected: *const Capture, actual: *const Capture) !void {
    try compareOutputs(&expected.outputs, &actual.outputs);
    try compareEvidence(&expected.evidence, &actual.evidence);
}
fn compareEvidence(x: anytype, y: @TypeOf(x)) !void {
    validateManifestJoin(x) catch return error.OutputMismatch;
    validateManifestJoin(y) catch return error.OutputMismatch;
    for ([_]@TypeOf(x){ x, y }) |e| if (e.read_count > e.reads.len or e.frontier_count > e.frontier.len or e.acceptance_count > e.acceptance.len or e.render_count > e.render.len) return error.OutputMismatch;
    if (x.terminal == null or y.terminal == null) return error.OutputMismatch;
    inline for (.{ "final_frame", "final_call_sequence", "final_gate", "final_observation_sequence" }) |field| if (@field(x.terminal.?, field) != @field(y.terminal.?, field)) return error.OutputMismatch;
    inline for (.{ "final_frame", "final_call_sequence", "final_gate", "calls_opened", "calls_closed" }) |field| if (@field(x.render_terminal, field) != @field(y.render_terminal, field)) return error.OutputMismatch;
    if (x.read_count != y.read_count or x.frontier_count != y.frontier_count or x.acceptance_count != y.acceptance_count or x.render_count != y.render_count) return error.OutputMismatch;
    if (x.terminal.?.manifest.renderer_identity == y.terminal.?.manifest.renderer_identity) return error.OutputMismatch;
    for (x.reads[0..x.read_count], y.reads[0..y.read_count]) |old, fresh| {
        if (old.sequence != fresh.sequence or !std.meta.eql(old.key, fresh.key) or !std.meta.eql(old.anchors, fresh.anchors) or std.meta.activeTag(old.payload) != std.meta.activeTag(fresh.payload)) return error.OutputMismatch;
        switch (old.payload) {
            .query_reads => |read| {
                var normalized = read;
                // Only real host timing provenance differs. The measurement
                // actually consumed by this query and every input read agree.
                normalized.local_measurement = fresh.payload.query_reads.local_measurement;
                if (!std.meta.eql(normalized, fresh.payload.query_reads)) return error.OutputMismatch;
            },
            .throughput => |fold| {
                const actual_fold = fresh.payload.throughput;
                if (fold.job != actual_fold.job or fold.count != actual_fold.count or fold.attempted != actual_fold.attempted or fold.before.version != actual_fold.before.version or fold.after.version != actual_fold.after.version) return error.OutputMismatch;
            },
            else => if (!std.meta.eql(old.payload, fresh.payload)) return error.OutputMismatch,
        }
    }
    for (x.frontier[0..x.frontier_count], y.frontier[0..y.frontier_count]) |old, fresh| {
        var normalized = old;
        normalized.incarnation = fresh.incarnation;
        normalized.generation = fresh.generation;
        normalized.owner_identity = fresh.owner_identity;
        if (!std.meta.eql(normalized, fresh)) return error.OutputMismatch;
    }
    for (x.acceptance[0..x.acceptance_count], y.acceptance[0..y.acceptance_count]) |old, fresh| {
        var normalized = old;
        normalized.incarnation = fresh.incarnation;
        normalized.generation = fresh.generation;
        normalized.owner_identity = fresh.owner_identity;
        if (!std.meta.eql(normalized, fresh)) return error.OutputMismatch;
    }
    for (x.render[0..x.render_count], y.render[0..y.render_count]) |old, fresh| {
        var normalized = old;
        normalized.incarnation = fresh.incarnation;
        normalized.generation = fresh.generation;
        if (!std.meta.eql(normalized, fresh)) return error.OutputMismatch;
    }
}

test "readiness causal reconstructs real Planner and Opus from queued running completed and unblocked cuts" {
    const cuts = [_]Cut{
        .{ .worker = .queued, .render = .after_control },
        .{ .worker = .running, .render = .before_pcm_release },
        .{ .worker = .completed, .render = .before_pcm_release },
        .{ .worker = .unblocked, .render = .before_pcm_release },
        .{ .worker = .unblocked, .render = .after_control },
    };
    for (cuts) |cut| {
        const original = try execute(cut, .{ .read_delay_ns = 50_000 }, null);
        defer a.destroy(original);
        const drive = try derive(&original.evidence);
        for ([_]i64{ 0, 150_000 }) |delay| {
            const rebuilt = try execute(.{ .worker = .queued, .render = drive.render }, .{ .read_delay_ns = delay }, &drive);
            defer a.destroy(rebuilt);
            _ = try derive(&rebuilt.evidence);
            try compare(original, rebuilt);
            try t.expect(original.outputs.source_reads > 0 and rebuilt.outputs.source_reads > 0);
            try t.expect(rebuilt.outputs.worker_elapsed[0] > 0 and rebuilt.outputs.worker_elapsed[1] > 0);
            try t.expectEqual(delay != 0, rebuilt.outputs.delayed_reads > 0);
        }
    }
}

test "readiness causal rejects missing reordered misbound reads and terminals before completeness" {
    const original = try execute(.{ .worker = .queued, .render = .before_pcm_release }, .{}, null);
    defer a.destroy(original);
    _ = try derive(&original.evidence);
    const bad = try a.create(Evidence);
    defer a.destroy(bad);
    bad.* = original.evidence;
    bad.terminal = null;
    try t.expectError(error.InvalidEvidence, derive(bad));
    bad.* = original.evidence;
    bad.read_count -= 1;
    try t.expectError(error.InvalidEvidence, derive(bad));
    bad.* = original.evidence;
    std.mem.swap(w.Event, &bad.reads[1], &bad.reads[2]);
    try t.expectError(error.InvalidEvidence, derive(bad));
    bad.* = original.evidence;
    bad.reads[1].key.tick_serial += 1;
    try t.expectError(error.InvalidEvidence, derive(bad));
    bad.* = original.evidence;
    bad.terminal.?.manifest.stream_acceptance.owner_identity += 1;
    try t.expectError(error.InvalidEvidence, derive(bad));
    var query: usize = 0;
    while (original.evidence.reads[query].payload != .query_reads) : (query += 1) {}
    bad.* = original.evidence;
    bad.reads[query].payload.query_reads.sequence_before += 1;
    try t.expectError(error.InvalidEvidence, derive(bad));
    bad.* = original.evidence;
    bad.reads[query].payload.query_reads.outer_after += 32;
    try t.expectError(error.InvalidEvidence, derive(bad));
    bad.* = original.evidence;
    bad.reads[query].payload.query_reads.consumed += 1;
    try t.expectError(error.InvalidEvidence, derive(bad));
    bad.* = original.evidence;
    bad.reads[query].payload.query_reads.scanned -= 1;
    try t.expectError(error.InvalidEvidence, derive(bad));
    bad.* = original.evidence;
    bad.reads[query].key.handle.generation += 1;
    try t.expectError(error.InvalidEvidence, derive(bad));
    bad.* = original.evidence;
    bad.terminal.?.final_observation_sequence += 2;
    try t.expectError(error.InvalidEvidence, derive(bad));
    bad.* = original.evidence;
    bad.terminal.?.final_call_sequence += 2;
    try t.expectError(error.InvalidEvidence, derive(bad));
    bad.* = original.evidence;
    bad.render_terminal.final_call_sequence += 2;
    try t.expectError(error.InvalidEvidence, derive(bad));
    bad.* = original.evidence;
    bad.render_terminal.manifest.initial_call_sequence += 2;
    try t.expectError(error.InvalidEvidence, derive(bad));
    bad.* = original.evidence;
    bad.render_terminal.calls_closed -= 1;
    try t.expectError(error.InvalidEvidence, derive(bad));
    bad.* = original.evidence;
    bad.reads[query].payload.query_reads.pending_job = 256;
    try t.expectError(error.InvalidEvidence, derive(bad));
    bad.* = original.evidence;
    bad.read_count = bad.reads.len + 1;
    try t.expectError(error.InvalidEvidence, derive(bad));
    bad.* = original.evidence;
    bad.frontier_count = bad.frontier.len + 1;
    try t.expectError(error.InvalidEvidence, derive(bad));
    bad.* = original.evidence;
    bad.acceptance_count = bad.acceptance.len + 1;
    try t.expectError(error.InvalidEvidence, derive(bad));
    bad.* = original.evidence;
    bad.render_count = bad.render.len + 1;
    try t.expectError(error.InvalidEvidence, derive(bad));
    bad.* = original.evidence;
    bad.terminal.?.final_gate = 0;
    try t.expectError(error.InvalidEvidence, derive(bad));
    bad.* = original.evidence;
    bad.terminal.?.manifest.initial_observation_sequence = std.math.maxInt(u64) - 1;
    try t.expectError(error.InvalidEvidence, derive(bad));
    bad.* = original.evidence;
    bad.terminal.?.manifest.music_handle_incarnation += 1;
    try t.expectError(error.InvalidEvidence, derive(bad));
    bad.* = original.evidence;
    bad.terminal.?.manifest.music_context += 1;
    try t.expectError(error.InvalidEvidence, derive(bad));
    bad.* = original.evidence;
    bad.terminal.?.manifest.transport_epoch += 1;
    try t.expectError(error.InvalidEvidence, derive(bad));
    bad.* = original.evidence;
    bad.terminal.?.manifest.asset_generation += 1;
    try t.expectError(error.InvalidEvidence, derive(bad));
}

test "readiness causal withheld output corruption cannot change reconstruction" {
    const original = try execute(.{ .worker = .running, .render = .before_pcm_release }, .{}, null);
    defer a.destroy(original);
    const drive = try derive(&original.evidence);
    const rebuilt = try execute(.{ .worker = .queued, .render = drive.render }, .{ .read_delay_ns = 100_000 }, &drive);
    defer a.destroy(rebuilt);
    try compare(original, rebuilt);
    const bad = try a.create(Capture);
    defer a.destroy(bad);
    bad.* = original.*;
    bad.outputs.provisional.recheck = false;
    try t.expectError(error.OutputMismatch, compare(bad, rebuilt));
    bad.* = original.*;
    bad.outputs.final.id += 1;
    try t.expectError(error.OutputMismatch, compare(bad, rebuilt));
    bad.* = original.*;
    bad.outputs.schedule_hash[0] ^= 1;
    try t.expectError(error.OutputMismatch, compare(bad, rebuilt));
    bad.* = original.*;
    bad.outputs.receipt.receipts[0].executed_frame += 1;
    try t.expectError(error.OutputMismatch, compare(bad, rebuilt));
    bad.* = original.*;
    bad.outputs.pcm[bad.outputs.pcm.len - 1] = @bitCast(@as(u32, @bitCast(bad.outputs.pcm[bad.outputs.pcm.len - 1])) ^ 1);
    try t.expectError(error.OutputMismatch, compare(bad, rebuilt));
    var output_index: usize = 0;
    while (original.evidence.reads[output_index].payload != .query_output) : (output_index += 1) {}
    bad.* = original.*;
    bad.evidence.reads[output_index].payload.query_output.facts.available_frames += 1;
    _ = try derive(&bad.evidence); // Output-only mutation is invisible to driver.
    try t.expectError(error.OutputMismatch, compare(bad, rebuilt));
    bad.* = original.*;
    bad.evidence.reads[output_index].payload.query_output.projection.estimated_ready_frame = 0;
    _ = try derive(&bad.evidence);
    try t.expectError(error.OutputMismatch, compare(bad, rebuilt));
}

fn targetHandle(run: *f.Fixture) !f.streaming.Handle {
    for (run.service.slots, 0..) |*slot, i| if (slot.occupied and slot.asset.sound.key.id == run.descriptors[2].id) return .{ .index = @intCast(i), .generation = slot.generation };
    return error.MissingTargetWindow;
}
fn queryKey(run: *f.Fixture, handle: f.streaming.Handle) o.QueryKey {
    return .{ .interval_id = interval, .tick_serial = 1, .attempt_ordinal = 1, .handle = handle, .phase = @intFromEnum(cw.Phase.prepare), .context = run.owner.config.context, .control_epoch = run.owner.generation.?.director.?.request_epoch, .transport_epoch = run.owner.generation.?.transport.transport_epoch, .position = .{ .accepted_control_frame = run.renderer.renderFrame(), .control_tick = run.control.stream_control_tick, .input_order = run.control.stream_input_order } };
}
fn measuredQuery(run: *f.Fixture, key: o.QueryKey, tape: *w.MeasurementTape, read: *o.QueryRead) !f.planner.trace.Input {
    return run.service.readinessObserved(key.handle, key.position, key.context, key.control_epoch, read, key, tape.source());
}

test "readiness measurements distinguish missing null invalid version and another real input" {
    const run = try f.Fixture.create(.{});
    defer _ = run.finish() catch unreachable;
    _ = try run.owner.submitV1(run.bank_ref.?, .{ .set_state = .{ .state = f.target_state } });
    try run.pump();
    const key = queryKey(run, try targetHandle(run));
    const job_before = run.service.next_job;
    const generation_before = run.service.next_generation;
    const plan_before = run.owner.preparing.?.plan_id;
    var read: o.QueryRead = .{};
    var missing: w.MeasurementTape = .{ .facts = &.{} };
    try t.expectError(error.IncompleteTrace, measuredQuery(run, key, &missing, &read));
    try t.expect(read.has(.measurement) and !read.has(.sequence_after));
    try t.expectError(error.IncompleteTrace, missing.finish());
    const version = run.service.throughput.version;
    var facts = [_]w.MeasurementFact{.{ .key = key, .measurement = .{ .frames_per_second = null, .version = version } }};
    var tape: w.MeasurementTape = .{ .facts = &facts };
    read = .{};
    const absent_rate = try measuredQuery(run, key, &tape, &read);
    try tape.finish();
    try t.expect(read.local_measurement.frames_per_second != null and read.selected_measurement.frames_per_second == null);
    try t.expect(absent_rate.payload.readiness_snapshot.facts.throughput_pcm_frames_per_second == null);
    try t.expect(absent_rate.payload.readiness_snapshot.expected.estimated_ready_frame == null);
    facts[0].measurement = .{ .frames_per_second = 1, .version = version + 17 };
    tape = .{ .facts = &facts };
    read = .{};
    const alternate = try measuredQuery(run, key, &tape, &read);
    try tape.finish();
    try t.expect(alternate.payload.readiness_snapshot.expected.estimated_ready_frame.? > f.final_frame);
    // A consistent alternative external fact is a different input, not
    // detectable corruption without the original authenticated measurement.
    try t.expectEqual(@as(?u64, 1), alternate.payload.readiness_snapshot.facts.throughput_pcm_frames_per_second);
    try t.expectEqual(version + 17, alternate.payload.readiness_snapshot.facts.measurement_version);
    facts[0].measurement.version = 0;
    tape = .{ .facts = &facts };
    read = .{};
    try t.expectError(error.InvalidState, measuredQuery(run, key, &tape, &read));
    try t.expectEqual(@as(u32, 0), read.selected_measurement.version);
    facts[0].measurement.version = version;
    facts[0].key.handle.generation += 1;
    tape = .{ .facts = &facts };
    read = .{};
    try t.expectError(error.IncompleteTrace, measuredQuery(run, key, &tape, &read));
    facts[0].key = key;
    var later = key;
    later.attempt_ordinal += 1;
    later.position.input_order += 1;
    var ordered = [_]w.MeasurementFact{ facts[0], .{ .key = later, .measurement = facts[0].measurement } };
    tape = .{ .facts = &ordered };
    var source = tape.source();
    try t.expectError(error.IncompleteTrace, source.select(source.context, later));
    ordered[1] = ordered[0];
    tape = .{ .facts = &ordered };
    source = tape.source();
    _ = try source.select(source.context, key);
    try t.expectError(error.IncompleteTrace, source.select(source.context, key));
    tape = .{ .facts = &facts };
    try t.expectError(error.IncompleteTrace, tape.finish());
    try t.expectEqual(job_before, run.service.next_job);
    try t.expectEqual(generation_before, run.service.next_generation);
    try t.expectEqual(plan_before, run.owner.preparing.?.plan_id);
    try t.expect(run.owner.pending == null and !run.service.replay_mode);
}

const ParityMode = enum { unobserved, observed, overflow, allocation_failure, interval_plain, interval_budget };
fn parityRun(mode: ParityMode) !*Outputs {
    const run = try f.Fixture.create(.{});
    var finished = false;
    defer if (!finished) {
        _ = run.finish() catch unreachable;
    };
    const out = try a.create(Outputs);
    errdefer a.destroy(out);
    out.* = .{};
    const evidence = try a.create(Evidence);
    defer a.destroy(evidence);
    evidence.* = .{};
    var attached: ?Attached = null;
    var attached_live = false;
    defer if (attached_live) attached.?.close(run, evidence) catch unreachable;
    if (mode == .observed or mode == .overflow or mode == .interval_budget) {
        attached = try Attached.init(run, null);
        attached_live = true;
    }
    if (mode == .allocation_failure) {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
        try t.expectError(error.OutOfMemory, failing.allocator().create(w.Bridge));
    }
    _ = try run.owner.submitV1(run.bank_ref.?, .{ .set_state = .{ .state = f.target_state } });
    try run.pump();
    out.provisional = planOutput(run.owner.generation.?.scratch_plan.?);
    out.next_after_provisional = run.owner.next_plan_id;
    try run.workerDrain();
    try run.pump();
    out.final = planOutput(run.owner.generation.?.scratch_plan.?);
    out.next_after_final = run.owner.next_plan_id;
    const handle = run.owner.pending.?.block;
    const block = &run.control.scheduled.slots[handle.index].block;
    out.schedule_hash = block.content_hash;
    for (block.commands[0..2], 0..) |command, i| {
        out.commands[i] = command.identity;
        out.sequences[i] = command.sequence;
    }
    if (mode == .overflow) {
        // Real repeated background supply reads at a fixed paused Render
        // frontier fill the finite observer. No synthetic engine state/PCM.
        for (0..40) |_| {
            try run.pump();
            // Keep both independent peer rings consumed while withholding the
            // readiness consumer. This isolates its real finite-ring loss.
            while (try attached.?.frontier.pop(attached.?.cs)) |_| {}
            while (try attached.?.acceptance.pop(attached.?.ss)) |_| {}
        }
        const status = try attached.?.readiness.status(attached.?.qs);
        try t.expect(status.incomplete and status.failure == .queue_full and status.dropped_events > 0);
    }
    if (mode == .interval_plain or mode == .interval_budget) {
        const worker_jobs = run.worker_jobs;
        const source_reads = run.reads;
        const next_plan = run.owner.next_plan_id;
        // Every genuine tick emits at least its open/close pair. This finite
        // bound therefore reaches the interval budget even if supply shrinks.
        // The ordinary twin performs the exact same owner operations.
        for (0..w.events_per_interval / 2 + 1) |_| {
            try run.pump();
            if (attached) |*observer| {
                while (try observer.frontier.pop(observer.cs)) |_| {}
                while (try observer.acceptance.pop(observer.ss)) |_| {}
                while (try observer.readiness.pop(observer.qs)) |_| {}
            }
        }
        try t.expectEqual(worker_jobs, run.worker_jobs);
        try t.expectEqual(source_reads, run.reads);
        try t.expectEqual(next_plan, run.owner.next_plan_id);
        if (attached) |*observer| {
            const status = try observer.readiness.status(observer.qs);
            try t.expect(status.incomplete and status.failure == .interval_budget and status.dropped_events > 0);
        }
    }
    for (0..(f.final_frame - f.prelude_frames) / f.quantum) |i| {
        run.renderer.render(out.pcm[i * f.quantum * 2 ..][0 .. f.quantum * 2], f.quantum, 2);
        if (attached) |*observer| try observer.drainRender(evidence);
    }
    out.receipt = (try run.control.scheduleResult(handle)).?;
    if (attached) |*observer| {
        try observer.close(run, evidence);
        attached_live = false;
        try t.expectEqual(mode == .overflow or mode == .interval_budget, evidence.terminal.?.incomplete);
    }
    out.cleanup = try run.finish();
    finished = true;
    return out;
}

test "readiness observation allocation failure and real bounded overflow preserve decisions and all PCM bits" {
    const plain = try parityRun(.unobserved);
    defer a.destroy(plain);
    for ([_]ParityMode{ .observed, .overflow, .allocation_failure }) |mode| {
        const actual = try parityRun(mode);
        defer a.destroy(actual);
        try compareOutputs(plain, actual);
    }
    const interval_plain = try parityRun(.interval_plain);
    defer a.destroy(interval_plain);
    const interval_lost = try parityRun(.interval_budget);
    defer a.destroy(interval_lost);
    try compareOutputs(interval_plain, interval_lost);
    try t.expect(w.event_bytes <= 512 and w.scratch_bytes <= 512 and w.slot_storage_bytes <= 128 * 1024);
    std.debug.print("readiness witness bytes: event={d}, slots={d}, scratch={d}, bridge={d}, metadata={d}, attachment={d}, operation_scratch={d}\n", .{ w.event_bytes, w.slot_storage_bytes, w.scratch_bytes, w.bridge_bytes, w.bridge_metadata_bytes, rt.readiness_attachment_bytes, rt.readiness_operation_scratch_bytes });
}

const FailureCut = enum { odd_sequence, frame_mismatch, changed_final_sequence, outer_before, outer_after };
const FailureBarrier = struct {
    run: *f.Fixture,
    cut: FailureCut,
    start: std.atomic.Value(bool) = .init(false),
    held: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    abort: std.atomic.Value(bool) = .init(false),
    fn wait(self: *FailureBarrier, comptime field: []const u8) bool {
        const begin = std.Io.Clock.awake.now(t.io);
        while (!@field(self, field).load(.acquire)) {
            if (self.abort.load(.acquire)) return false;
            if (begin.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 5 * std.time.ns_per_s) {
                self.abort.store(true, .release);
                return false;
            }
            std.atomic.spinLoopHint();
        }
        return true;
    }
    fn hold(self: *FailureBarrier) void {
        self.held.store(true, .release);
        _ = self.wait("release");
    }
    fn frontier(raw: *anyopaque, stage: o.FrontierStage, _: u64) void {
        const self: *FailureBarrier = @ptrCast(@alignCast(raw));
        if ((self.cut == .odd_sequence and stage == .after_odd) or (self.cut == .frame_mismatch and stage == .after_even)) self.hold();
    }
    fn schedule(raw: *anyopaque, stage: rt.scheduler.GateStage) void {
        const self: *FailureBarrier = @ptrCast(@alignCast(raw));
        if ((self.cut == .changed_final_sequence or self.cut == .outer_after) and stage == .before_span) self.hold();
    }
    fn read(raw: *anyopaque, stage: o.ReadStage, _: u64) void {
        const self: *FailureBarrier = @ptrCast(@alignCast(raw));
        if (self.cut == .outer_before and stage == .before_outer_before) {
            self.start.store(true, .release);
            _ = self.wait("done");
        }
        if ((self.cut == .changed_final_sequence and stage == .before_final_sequence) or (self.cut == .outer_after and stage == .after_final_sequence)) {
            self.release.store(true, .release);
            _ = self.wait("done");
        }
    }
    fn render(self: *FailureBarrier) void {
        defer self.done.store(true, .release);
        if (!self.wait("start")) return;
        var pcm: [f.quantum * 2]f32 = undefined;
        self.run.renderer.render(&pcm, f.quantum, 2);
    }
};
fn failureQuery(cut: FailureCut) !o.QueryRead {
    const run = try f.Fixture.create(.{});
    defer _ = run.finish() catch unreachable;
    // Publish and consume the last source-prelude visibility receipts before
    // testing the standalone query. New source supply stays genuinely queued.
    var prelude: [f.quantum * 2]f32 = undefined;
    run.renderer.render(&prelude, f.quantum, 2);
    try run.pump();
    const handle: f.streaming.Handle = for (run.service.slots, 0..) |slot, i| {
        if (slot.occupied) break .{ .index = @intCast(i), .generation = slot.generation };
    } else return error.MissingSource;
    var barrier: FailureBarrier = .{ .run = run, .cut = cut };
    var read: o.QueryRead = .{};
    run.control.test_readiness_observation = &read;
    defer run.control.test_readiness_observation = null;
    run.service.test_frontier_hook = .{ .context = &barrier, .call = FailureBarrier.frontier };
    defer run.service.test_frontier_hook = null;
    run.service.test_readiness_hook = .{ .context = &barrier, .call = FailureBarrier.read };
    defer run.service.test_readiness_hook = null;
    run.control.scheduled.test_hook = .{ .context = &barrier, .call = FailureBarrier.schedule };
    defer run.control.scheduled.test_hook = null;
    const order = run.control.stream_input_order;
    const job = run.service.next_job;
    const generation = run.service.next_generation;
    const renderer = try std.Thread.spawn(.{}, FailureBarrier.render, .{&barrier});
    var joined = false;
    defer if (!joined) {
        barrier.abort.store(true, .release);
        renderer.join();
    };
    if (cut != .outer_before) {
        barrier.start.store(true, .release);
        if (!barrier.wait("held")) return error.InterleaveTimeout;
    }
    try t.expectError(error.InvalidState, run.control.streamReadiness(handle, run.owner.config.context, run.owner.generation.?.director.?.request_epoch));
    barrier.release.store(true, .release);
    renderer.join();
    joined = true;
    if (barrier.abort.load(.acquire)) return error.InterleaveTimeout;
    const prefix = o.bit(.order) | o.bit(.outer_before);
    const early = prefix | o.bit(.stopped_first) | o.bit(.mode) | o.bit(.stopped_second) | o.bit(.sequence_before);
    const full = early | o.bit(.observation_frame) | o.bit(.consumed) | o.bit(.produced) | o.bit(.pending) | o.bit(.measurement) | o.bit(.failure) | o.bit(.cancel) | o.bit(.sequence_after) | o.bit(.outer_after);
    const mask = switch (cut) {
        .outer_before => prefix,
        .odd_sequence => early,
        .frame_mismatch => early | o.bit(.observation_frame),
        .changed_final_sequence => full & ~o.bit(.outer_after),
        .outer_after => full,
    };
    try t.expectEqual(mask, read.reached);
    try t.expectEqual(@as(u32, @intFromError(error.InvalidState)), read.error_code);
    try t.expectEqual(order, run.control.stream_input_order);
    try t.expectEqual(job, run.service.next_job);
    try t.expectEqual(generation, run.service.next_generation);
    try t.expect(run.owner.pending == null and run.owner.preparing == null);
    for (run.service.slots) |*slot| if (slot.occupied) try t.expect(!slot.cancel.load(.acquire) and !slot.pcm_ring.stopped.load(.acquire));
    return read;
}

test "readiness real torn publication cuts reconstruct exact query failure without lifecycle mutation" {
    // A bank-directed failed collection may retire/cancel its request. That
    // lifecycle is unsupported here, not discarded, retried or declared safe.
    // This separate direct query specimen performs no such owner mutation.
    for ([_]FailureCut{ .odd_sequence, .frame_mismatch, .changed_final_sequence, .outer_before, .outer_after }) |cut| {
        var original = try failureQuery(cut);
        const rebuilt = try failureQuery(cut);
        original.local_measurement = rebuilt.local_measurement;
        original.selected_measurement = rebuilt.selected_measurement;
        try t.expectEqualDeep(original, rebuilt);
    }
}

test "readiness bridge lifetime pins peers and rejects detach before close and drain" {
    const run = try f.Fixture.create(.{});
    defer _ = run.finish() catch unreachable;
    var attached = try Attached.init(run, null);
    const evidence = try a.create(Evidence);
    defer a.destroy(evidence);
    evidence.* = .{};
    var closed = false;
    defer if (!closed) attached.close(run, evidence) catch unreachable;
    try t.expectError(error.InvalidState, run.control.detachReadinessWitness(attached.qs));
    try t.expectError(error.DrainPending, run.control.closeControlFrontierWitness(attached.cs));
    try run.pump();
    const token = try run.renderer.acquireDeviceQuiescence();
    try run.control.closeReadinessWitness(attached.qs, run.renderer, token);
    try run.renderer.releaseDeviceQuiescence(token);
    try t.expectError(error.Undrained, run.control.detachReadinessWitness(attached.qs));
    var stale = attached.qs;
    stale.generation += 1;
    try t.expectError(error.StaleSession, attached.readiness.pop(stale));
    try attached.close(run, evidence);
    closed = true;
}

test "readiness throughput fold rejects zero measurements and version exhaustion without mutation" {
    const initial: f.streaming.prefetch.Throughput = .{ .frames_per_second = 2000, .version = 7 };
    var value = initial;
    try t.expectError(error.InvalidMeasurement, value.observe(0, 1));
    try t.expectEqualDeep(initial, value);
    try t.expectError(error.InvalidMeasurement, value.observe(1024, 0));
    try t.expectEqualDeep(initial, value);
    value.version = std.math.maxInt(u32);
    const exhausted = value;
    try t.expectError(error.InvalidMeasurement, value.observe(1024, 1000));
    try t.expectEqualDeep(exhausted, value);
}

fn validateReadChain(e: *const Evidence) !void {
    try require(e.read_count <= e.reads.len);
    const terminal = e.terminal orelse return error.InvalidEvidence;
    try require(!terminal.incomplete and terminal.events_attempted == e.read_count and terminal.events_published == e.read_count);
    var tick: u64 = 0;
    var ordinal: u64 = 0;
    for (e.reads[0..e.read_count], 0..) |event, i| {
        try require(event.sequence == i + 1 and event.incarnation == terminal.incarnation and event.generation == terminal.generation);
        if (event.payload == .tick_open) {
            try require(event.key.tick_serial > tick);
            tick = event.key.tick_serial;
            ordinal = 0;
        } else {
            try require(event.key.tick_serial == tick);
            if (event.payload == .query_reads or event.payload == .supply) {
                ordinal += 1;
                try require(event.key.attempt_ordinal == ordinal);
            }
            if (event.payload == .query_output) try require(event.key.attempt_ordinal == ordinal);
        }
    }
}
const FailedQueryProbe = struct {
    run: *f.Fixture,
    called: bool = false,
    result: ?anyerror = null,
    before: u64 = 0,
    after: u64 = 0,
    fn hook(raw: *anyopaque, stage: f.music.MusicRuntime.TickStage) void {
        const self: *FailedQueryProbe = @ptrCast(@alignCast(raw));
        if (stage != .before_stream_readiness or self.called) return;
        self.called = true;
        const handle = targetHandle(self.run) catch |err| {
            self.result = err;
            return;
        };
        self.before = self.run.control.stream_input_order;
        const scope = self.run.owner.tick_scope.?;
        _ = scope.streamReadiness(handle, 0, 0) catch |err| {
            self.result = err;
            self.after = self.run.control.stream_input_order;
            return;
        };
        self.result = error.UnexpectedQuerySuccess;
        self.after = self.run.control.stream_input_order;
    }
};
test "readiness failed real TickV1 query preserves explicit zero keys and advances only attempt ordinal" {
    const run = try f.Fixture.create(.{});
    defer _ = run.finish() catch unreachable;
    var attached = try Attached.init(run, null);
    const evidence = try a.create(Evidence);
    defer a.destroy(evidence);
    evidence.* = .{};
    var closed = false;
    defer if (!closed) attached.close(run, evidence) catch unreachable;
    var probe: FailedQueryProbe = .{ .run = run };
    run.owner.test_tick_hook = .{ .context = &probe, .call = FailedQueryProbe.hook };
    defer run.owner.test_tick_hook = null;
    _ = try run.owner.submitV1(run.bank_ref.?, .{ .set_state = .{ .state = f.target_state } });
    try run.pump();
    try t.expect(probe.called and probe.result != null);
    try t.expectEqual(@as(anyerror, error.InvalidState), probe.result.?);
    try t.expectEqual(probe.before, probe.after);
    try t.expect(run.owner.pending == null and run.owner.preparing != null);
    try attached.close(run, evidence);
    closed = true;
    try validateReadChain(evidence);
    var failed: ?usize = null;
    var successful: usize = 0;
    for (evidence.reads[0..evidence.read_count], 0..) |event, i| if (event.payload == .query_reads) {
        if (event.payload.query_reads.error_code != 0) {
            try t.expect(failed == null);
            failed = i;
            try t.expectEqual(@as(u64, 0), event.key.context);
            try t.expectEqual(@as(u64, 0), event.key.control_epoch);
            try t.expectEqual(@as(u32, @intFromError(error.InvalidState)), event.payload.query_reads.error_code);
            try t.expect(i + 1 < evidence.read_count and evidence.reads[i + 1].payload != .query_output);
        } else successful += 1;
    };
    try t.expect(failed != null);
    try t.expectEqual(@as(usize, 2), successful);
    // Even if a damaged container updates counts and event sequence, the
    // missing failed attempt leaves a producer-local ordinal hole.
    const bad = try a.create(Evidence);
    defer a.destroy(bad);
    bad.* = evidence.*;
    for (failed.?..bad.read_count - 1) |i| {
        bad.reads[i] = bad.reads[i + 1];
        bad.reads[i].sequence = i + 1;
    }
    bad.read_count -= 1;
    bad.terminal.?.events_attempted -= 1;
    bad.terminal.?.events_published -= 1;
    try t.expectError(error.InvalidEvidence, validateReadChain(bad));
}

fn sequenceBoundarySpecimen(seed_near_limit: bool) ![f.quantum * 2]f32 {
    const run = try f.Fixture.create(.{});
    defer _ = run.finish() catch unreachable;
    // Explicit synthetic metadata-boundary setup, before every observer is
    // attached. This is not a natural long-run trace or a reconstruction input.
    if (seed_near_limit) run.service.observation_sequence.store(std.math.maxInt(u64) - 1, .release);
    var attached = try Attached.init(run, null);
    const evidence = try a.create(Evidence);
    defer a.destroy(evidence);
    evidence.* = .{};
    var closed = false;
    defer if (!closed) attached.close(run, evidence) catch unreachable;
    var pcm: [f.quantum * 2]f32 = undefined;
    run.renderer.render(&pcm, f.quantum, 2);
    if (seed_near_limit) try t.expectEqual(@as(u64, 0), run.service.observation_sequence.load(.acquire));
    try attached.close(run, evidence);
    closed = true;
    try t.expectEqual(seed_near_limit, evidence.terminal.?.incomplete);
    try t.expectEqual(if (seed_near_limit) w.Failure.frontier_mismatch else w.Failure.none, evidence.terminal.?.failure);
    try t.expectEqual(evidence.terminal.?.manifest.initial_gate + 1, evidence.terminal.?.final_gate);
    return pcm;
}
test "readiness real Render sequence wrap fails closure without changing PCM or cleanup" {
    const ordinary = try sequenceBoundarySpecimen(false);
    const wrapped = try sequenceBoundarySpecimen(true);
    for (ordinary, wrapped) |x, y| try t.expectEqual(@as(u32, @bitCast(x)), @as(u32, @bitCast(y)));
}

// A second bounded interval continues the exact live owners at the point where
// the readiness prefix has published the target but Render has not entered it.
// Both intervals retain their own complete peer joins and share one real seam.
const handoff_frame: u64 = 768;
const handoff_end: u64 = 1792;
const handoff_samples = (handoff_end - handoff_frame) * 2;
const HandoffCut = enum { empty, first_command, all_commands, phase, terminal };
const SourceOutput = struct {
    group: rt.GroupHandle,
    segment: u64,
    state: u64,
    anchor_render: u64,
    anchor_elapsed: u64,
    tempo: u64,
    transport_epoch: u64,
    device_epoch: u64,
};
fn sourceOutput(run: *f.Fixture) SourceOutput {
    const generation = run.owner.generation.?;
    const transport = generation.transport;
    return .{ .group = run.owner.active_group.?, .segment = run.owner.rendering_segment, .state = generation.loaded.tables.states[generation.director.?.committed_state].key.id, .anchor_render = transport.anchor_render, .anchor_elapsed = transport.anchor_elapsed, .tempo = transport.map.tempo.key.id, .transport_epoch = transport.transport_epoch, .device_epoch = transport.device_epoch };
}
const AcquisitionConstraint = struct {
    key: o.QueryKey,
    kind: w.AcquisitionKind,
    handle: rt.scheduler.Handle,
    plan: ?rt.scheduler.Handle,
    token: ?f.music.PhaseToken,
    batch_id: u64,
    content_hash: [32]u8,
    cursor: u16,
    observed: u64,
    validation_state: ?rt.scheduler.State,
    first_state: ?u8,
    second_state: ?u8,
};
const HandoffDriving = struct {
    manifest: w.Manifest,
    cut: HandoffCut,
    acquisitions: [128]AcquisitionConstraint = undefined,
    acquisition_count: usize = 0,
    measurements: [16]w.MeasurementFact = undefined,
    measurement_count: usize = 0,
};
// Default-disabled invalidation witnessing intentionally stops its joined
// observation stream. Engine parity uses only external query measurements and
// the same physical cut; it cannot claim a complete acquisition reconstruction.
const HandoffParityInput = struct {
    manifest: w.Manifest,
    cut: HandoffCut,
    measurements: [16]w.MeasurementFact,
    measurement_count: usize,
};
const HandoffRequest = struct {
    cut: HandoffCut,
    input: ?*const HandoffDriving = null,
    unsupported_parity: ?*const HandoffParityInput = null,
    observe_terminal_invalidations: bool = true,
};
const HandoffCapture = struct {
    evidence: Evidence = .{},
    source_before: SourceOutput = undefined,
    source_at_poll: SourceOutput = undefined,
    source_after: SourceOutput = undefined,
    source_final: SourceOutput = undefined,
    retained_block: rt.scheduler.Handle = undefined,
    retained_plan: rt.scheduler.Handle = undefined,
    first_receipt: rt.ScheduleResult = undefined,
    cancellation: ?rt.CancellationResult = null,
    next_provisional: PlanOutput = undefined,
    next_final: PlanOutput = undefined,
    next_hash: [32]u8 = undefined,
    next_commands: [2]rt.scheduler.CommandIdentity = undefined,
    next_sequences: [2]u64 = undefined,
    next_receipt: rt.ScheduleResult = undefined,
    worker_jobs_before: usize = 0,
    worker_jobs_after: usize = 0,
    pcm: [handoff_samples]f32 = undefined,
};
const HandoffInterleave = struct {
    run: *f.Fixture,
    cut: HandoffCut,
    result: *HandoffCapture,
    start: std.atomic.Value(bool) = .init(false),
    held: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    abort: std.atomic.Value(bool) = .init(false),
    commands: u16 = 0,
    began: bool = false,
    polled: bool = false,
    fn wait(self: *HandoffInterleave, comptime field: []const u8) bool {
        const begin = std.Io.Clock.awake.now(t.io);
        while (!@field(self, field).load(.acquire)) {
            if (self.abort.load(.acquire)) return false;
            if (begin.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 5 * std.time.ns_per_s) {
                self.abort.store(true, .release);
                return false;
            }
            std.atomic.spinLoopHint();
        }
        return true;
    }
    fn scheduleHook(raw: *anyopaque, stage: rt.scheduler.GateStage) void {
        const self: *HandoffInterleave = @ptrCast(@alignCast(raw));
        if (self.held.load(.acquire)) return;
        if (stage == .command_receipt) self.commands += 1;
        const selected = switch (self.cut) {
            .empty => stage == .before_group,
            .first_command => stage == .command_receipt and self.commands == 1,
            .all_commands => stage == .command_receipt and self.commands == 2,
            .phase => stage == .executed_phase,
            .terminal => stage == .terminal_state,
        };
        if (!selected) return;
        self.held.store(true, .release);
        _ = self.wait("release");
    }
    fn collectHook(raw: *anyopaque, stage: f.music.MusicRuntime.CollectStage) void {
        const self: *HandoffInterleave = @ptrCast(@alignCast(raw));
        if (stage == .after_frame_observation and !self.began) {
            // Runtime completion consumption/reconciliation happened before
            // this point, while Render was stopped at the joined seam.
            self.began = true;
            self.start.store(true, .release);
            _ = self.wait("held");
        }
        if (stage == .after_phase_poll and !self.polled) {
            self.polled = true;
            self.result.source_at_poll = sourceOutput(self.run);
            self.release.store(true, .release);
            if (!self.wait("done")) return;
            // The block is still retained here. These are comparison-only
            // actual records, copied after Render's real terminal publication.
            const slot = &self.run.control.scheduled.slots[self.result.retained_block.index];
            self.result.first_receipt = .{ .disposition = slot.disposition, .admission = slot.admission, .cancellation = slot.cancellation, .receipts = slot.receipts, .count = slot.receipt_count };
            // Schedule acknowledgement, retired-group/window collection and
            // all further preparation occur only after Render has completed.
        }
    }
    fn renderMain(self: *HandoffInterleave) void {
        defer self.done.store(true, .release);
        if (!self.wait("start")) return;
        self.run.renderer.render(self.result.pcm[0 .. f.quantum * 2], f.quantum, 2);
    }
};
fn pumpHandoff(run: *f.Fixture, attached: *Attached, out: *HandoffCapture) !void {
    try run.pump();
    try attached.drainControl(&out.evidence);
    try attached.drainRender(&out.evidence);
}
fn expectPlanSource(plan: *const f.planner.TransitionPlan, source: SourceOutput) !void {
    try t.expectEqual(source.group.generation, plan.source_group.?);
    try t.expectEqual(source.segment, plan.source_segment);
    try t.expectEqual(source.state, plan.from_state);
    try t.expectEqual(source.anchor_render, plan.source_anchor_render);
    try t.expectEqual(source.anchor_elapsed, plan.source_anchor_elapsed);
    try t.expectEqual(source.tempo, plan.source_tempo_id);
    try t.expectEqual(source.device_epoch, plan.source_device_epoch);
    try t.expectEqual(source.transport_epoch, plan.transport_epoch);
}
fn validateHandoffRequest(request: HandoffRequest) !void {
    if (request.input) |input| try require(request.observe_terminal_invalidations and request.unsupported_parity == null and input.cut == request.cut and input.acquisition_count <= input.acquisitions.len and input.measurement_count <= input.measurements.len);
    if (request.unsupported_parity) |input| try require(!request.observe_terminal_invalidations and request.input == null and request.cut == .phase and input.cut == request.cut and input.measurement_count <= input.measurements.len);
}
fn executeHandoff(run: *f.Fixture, prefix: *const Evidence, request: HandoffRequest) !*HandoffCapture {
    try validateHandoffRequest(request);
    const out = try a.create(HandoffCapture);
    errdefer a.destroy(out);
    out.* = .{};
    out.source_before = sourceOutput(run);
    out.retained_block = run.owner.pending.?.block;
    out.retained_plan = run.owner.pending.?.plan;
    out.worker_jobs_before = run.worker_jobs;
    try t.expectEqual(handoff_frame, run.renderer.renderFrame());
    try t.expectEqual(f.source_segment.value(), out.source_before.segment);
    const measurements: ?[]const w.MeasurementFact = if (request.input) |input| input.measurements[0..input.measurement_count] else if (request.unsupported_parity) |input| input.measurements[0..input.measurement_count] else null;
    var tape: w.MeasurementTape = .{ .facts = measurements orelse &.{} };
    var attached = try Attached.initModes(run, if (measurements != null) tape.source() else null, true, request.observe_terminal_invalidations);
    var live = true;
    defer if (live) attached.close(run, &out.evidence) catch unreachable;
    try validateHandoffSeam(prefix, attached.readiness.manifest);
    if (request.input) |input| try validateFreshBinding(input.manifest, attached.readiness.manifest);
    if (request.unsupported_parity) |input| try validateFreshBinding(input.manifest, attached.readiness.manifest);
    var acquisition_tape: HandoffReadTape = .{ .input = request.input };
    if (request.input != null) {
        attached.readiness.test_before_acquire_hook = .{ .context = &acquisition_tape, .call = HandoffReadTape.before };
        attached.readiness.test_before_publish_hook = .{ .context = &acquisition_tape, .call = HandoffReadTape.after };
    }
    var context: HandoffInterleave = .{ .run = run, .cut = request.cut, .result = out };
    run.control.scheduled.test_hook = .{ .context = &context, .call = HandoffInterleave.scheduleHook };
    run.owner.test_collect_hook = .{ .context = &context, .call = HandoffInterleave.collectHook };
    const renderer = try std.Thread.spawn(.{}, HandoffInterleave.renderMain, .{&context});
    var joined = false;
    defer {
        run.owner.test_collect_hook = null;
        run.control.scheduled.test_hook = null;
        if (!joined) {
            context.abort.store(true, .release);
            renderer.join();
        }
    }
    try pumpHandoff(run, &attached, out);
    renderer.join();
    joined = true;
    run.owner.test_collect_hook = null;
    run.control.scheduled.test_hook = null;
    if (context.abort.load(.acquire)) return error.InterleaveTimeout;
    try t.expect(context.began and context.polled and context.held.load(.acquire));
    const phase_visible = request.cut == .phase or request.cut == .terminal;
    try t.expectEqual(if (phase_visible) f.target_segment.value() else f.source_segment.value(), out.source_at_poll.segment);
    try t.expectEqual(if (phase_visible) handoff_frame else out.source_before.anchor_render, out.source_at_poll.anchor_render);
    if (!phase_visible) try t.expect(std.meta.eql(out.source_before, out.source_at_poll));
    try t.expectEqual(@as(u16, 2), out.first_receipt.count);
    try t.expectEqual(request.cut != .terminal, run.owner.pending != null);
    // A visible phase with an earlier nonterminal block read commits the
    // target immediately. Ordinary preparation then publishes a stale-intent
    // invalidation against that already-complete plan. Preserve this real
    // behavior and execute exactly one subsequent gate to acquire too_late.
    if (request.cut == .phase) {
        const invalidation = run.owner.pending.?.invalidation orelse return error.MissingInvalidation;
        run.renderer.render(out.pcm[f.quantum * 2 ..][0 .. f.quantum * 2], f.quantum, 2);
        try attached.drainRender(&out.evidence);
        const intent = &run.control.scheduled.intents[invalidation.index];
        try t.expectEqual(@as(u8, 3), intent.state.load(.acquire));
        out.cancellation = .{ .admission = intent.admission.?, .receipt = intent.receipt.? };
        try t.expectEqual(.cancel_too_late, out.cancellation.?.receipt.kind);
        try t.expectEqual(.too_late, out.cancellation.?.receipt.result);
    }
    // Late acquisitions catch up through the ordinary next integrated tick;
    // the phase case also consumes its genuine cancellation result here.
    try pumpHandoff(run, &attached, out);
    out.source_after = sourceOutput(run);
    try t.expect(run.owner.pending == null);
    try t.expectEqual(f.target_segment.value(), out.source_after.segment);
    try t.expectEqual(f.target_state.value(), out.source_after.state);
    try t.expectEqual(handoff_frame, out.source_after.anchor_render);
    try t.expectEqual(@as(u64, 0), out.source_after.anchor_elapsed);
    try t.expect(!out.source_after.group.eql(out.source_before.group));
    try run.workerDrain();
    try pumpHandoff(run, &attached, out);
    _ = try run.owner.submitV1(run.bank_ref.?, .{ .set_state = .{ .state = f.source_state } });
    try pumpHandoff(run, &attached, out);
    const provisional = run.owner.generation.?.scratch_plan.?;
    out.next_provisional = planOutput(provisional);
    try expectPlanSource(provisional, out.source_after);
    try t.expect(run.owner.pending == null and run.owner.preparing != null and provisional.requires_pcm_recheck);
    try run.workerDrain();
    try pumpHandoff(run, &attached, out);
    const next = run.owner.generation.?.scratch_plan.?;
    out.next_final = planOutput(next);
    try expectPlanSource(next, out.source_after);
    try t.expect(run.owner.pending != null and run.owner.preparing == null and !next.requires_pcm_recheck);
    // Authored target exit is tick128, 640 frames after the actually acquired
    // target clock anchor. This expectation is never a Planner input.
    try t.expectEqual(out.source_after.anchor_render + 640, next.execute_frame);
    const handle = run.owner.pending.?.block;
    const block = &run.control.scheduled.slots[handle.index].block;
    try t.expectEqual(@as(u16, 2), block.count);
    out.next_hash = block.content_hash;
    for (block.commands[0..2], 0..) |command, i| {
        out.next_commands[i] = command.identity;
        out.next_sequences[i] = command.sequence;
    }
    try run.workerDrain();
    try pumpHandoff(run, &attached, out);
    out.worker_jobs_after = run.worker_jobs;
    try t.expect(out.worker_jobs_after > out.worker_jobs_before);
    const rendered: usize = if (request.cut == .phase) 2 else 1;
    for (rendered..(handoff_end - handoff_frame) / f.quantum) |i| {
        run.renderer.render(out.pcm[i * f.quantum * 2 ..][0 .. f.quantum * 2], f.quantum, 2);
        try attached.drainRender(&out.evidence);
    }
    out.next_receipt = (try run.control.scheduleResult(handle)) orelse return error.MissingScheduleReceipt;
    try t.expectEqual(@as(u16, 2), out.next_receipt.count);
    try pumpHandoff(run, &attached, out);
    out.source_final = sourceOutput(run);
    try t.expectEqual(f.source_segment.value(), out.source_final.segment);
    try t.expectEqual(out.next_final.execute, out.source_final.anchor_render);
    if (measurements != null) try tape.finish();
    if (request.input != null) try acquisition_tape.finish();
    attached.readiness.test_before_acquire_hook = null;
    attached.readiness.test_before_publish_hook = null;
    try attached.close(run, &out.evidence);
    live = false;
    return out;
}
fn validateHandoffSeam(prefix: *const Evidence, suffix: w.Manifest) !void {
    const closed = prefix.terminal orelse return error.InvalidEvidence;
    const old = closed.manifest;
    try require(!closed.incomplete and closed.final_frame == handoff_frame);
    inline for (.{ "renderer_identity", "music_handle_incarnation", "music_context", "transport_epoch", "asset_generation", "bank_hash", "profile_hash" }) |field| try require(std.meta.eql(@field(old, field), @field(suffix, field)));
    try require(old.control_frontier.owner_identity == suffix.control_frontier.owner_identity and old.stream_acceptance.owner_identity == suffix.stream_acceptance.owner_identity);
    try require(suffix.initial_frame == closed.final_frame and suffix.initial_gate == closed.final_gate and suffix.initial_call_sequence == closed.final_call_sequence and suffix.initial_observation_sequence == closed.final_observation_sequence);
    try require(old.render_incarnation != suffix.render_incarnation and old.control_frontier.incarnation != suffix.control_frontier.incarnation and old.stream_acceptance.incarnation != suffix.stream_acceptance.incarnation);
}

test "readiness causal real receipt count phase and terminal cuts continue the same source clock and Planner" {
    for ([_]HandoffCut{ .empty, .first_command, .all_commands, .phase, .terminal }) |cut| {
        const original = try executeChain(.{ .worker = .queued, .render = .after_control }, .{}, null, .{ .cut = cut });
        defer a.destroy(original);
        defer a.destroy(original.handoff.?);
        _ = try derivePrefix(&original.evidence, handoff_frame);
        try validateManifestJoin(&original.handoff.?.evidence);
        try t.expect(!original.handoff.?.evidence.terminal.?.incomplete);
    }
}

fn validateHandoffEnvelope(prefix: *const Evidence, e: *const Evidence) !void {
    try require(e.read_count <= e.reads.len and e.frontier_count <= e.frontier.len and e.acceptance_count <= e.acceptance.len and e.render_count <= e.render.len);
    try validateManifestJoin(e);
    const terminal = e.terminal orelse return error.InvalidEvidence;
    const m = terminal.manifest;
    try validateHandoffSeam(prefix, m);
    try require(m.capture_acquisitions and !prefix.terminal.?.manifest.capture_acquisitions);
    try require(!terminal.incomplete and terminal.failure == .none and terminal.dropped_events == 0);
    try require(terminal.events_attempted == e.read_count and terminal.events_published == e.read_count);
    try require(terminal.ticks_opened == 7 and terminal.ticks_closed == 7);
    try require(e.render_terminal.manifest.capture_terminal_invalidations);
    try require(!e.frontier_terminal.incomplete and !e.acceptance_terminal.incomplete and !e.render_terminal.incomplete);
    try require(e.frontier_terminal.events_published == e.frontier_count and e.acceptance_terminal.events_published == e.acceptance_count and e.render_terminal.events_published == e.render_count);
    try require(peerEqual(e.frontier_terminal, m.control_frontier) and peerEqual(e.acceptance_terminal, m.stream_acceptance));
    const calls = (handoff_end - handoff_frame) / f.quantum;
    try require(terminal.final_frame == handoff_end and terminal.final_gate == m.initial_gate + calls and terminal.final_call_sequence == m.initial_call_sequence + calls * 2 and terminal.final_observation_sequence == m.initial_observation_sequence + calls * 2);
    try require(e.render_terminal.final_frame == terminal.final_frame and e.render_terminal.final_gate == terminal.final_gate and e.render_terminal.final_call_sequence == terminal.final_call_sequence and e.render_terminal.calls_opened == calls and e.render_terminal.calls_closed == calls);
    for (e.frontier[0..e.frontier_count], 0..) |event, i| try require(event.sequence == i + 1 and peerEqual(event, m.control_frontier));
    for (e.acceptance[0..e.acceptance_count], 0..) |event, i| try require(event.sequence == i + 1 and peerEqual(event, m.stream_acceptance));
    var count: u64 = 0;
    var open = false;
    var gates: u64 = 0;
    for (e.render[0..e.render_count], 0..) |event, i| {
        try require(event.sequence == i + 1 and event.incarnation == m.render_incarnation and event.generation == m.render_generation);
        if (event.payload == .call_begin) {
            try require(!open and event.payload.call_begin.valid and event.payload.call_begin.requested_frames == f.quantum and event.payload.call_begin.channels == 2);
            try require(event.frame == handoff_frame + count * f.quantum and event.gate == m.initial_gate + count);
            open = true;
        } else {
            try require(event.gate == m.initial_gate + count + 1);
            try require(event.frame == handoff_frame + (count + @as(u64, @intFromBool(event.payload == .call_end))) * f.quantum);
        }
        try require(open and event.render_call_sequence == m.initial_call_sequence + count * 2 + 1);
        if (event.payload == .gate_end) {
            gates += 1;
            try require(event.payload.gate_end == handoff_frame + gates * f.quantum);
        }
        if (event.payload == .call_end) {
            count += 1;
            try require(event.payload.call_end.completed and event.payload.call_end.error_code == 0 and event.payload.call_end.frame_end == handoff_frame + count * f.quantum);
            open = false;
        }
    }
    try require(!open and count == calls and gates == calls);
}
fn publishedBlock(prefix: *const Evidence, suffix: *const Evidence, acquired: w.Acquisition) !void {
    var found: usize = 0;
    for ([_]*const Evidence{ prefix, suffix }) |e| for (e.render[0..e.render_count]) |event| if (event.payload == .scan_chunk) {
        for (event.payload.scan_chunk.reads) |read| if (read.state == .published and read.slot_index == acquired.handle.index and read.generation == acquired.handle.generation) {
            try require(read.batch_id == acquired.batch_id and std.meta.eql(read.content_hash, acquired.content_hash) and read.command_count == 2);
            found += 1;
        };
    };
    try require(found == 1);
}
fn deriveHandoff(prefix: *const Evidence, e: *const Evidence) !HandoffDriving {
    _ = try derivePrefix(prefix, handoff_frame);
    try validateHandoffEnvelope(prefix, e);
    const terminal = e.terminal.?;
    var drive: HandoffDriving = .{ .manifest = terminal.manifest, .cut = undefined };
    const Ledger = struct { block: rt.scheduler.Handle, plan: rt.scheduler.Handle, batch: u64, hash: [32]u8, receipt_cursor: u16 = 0, phase_cursor: u16 = 0 };
    var ledgers: [2]Ledger = undefined;
    var ledger_count: usize = 0;
    var tick_count: usize = 0;
    var tick: u64 = 0;
    var ordinal: u64 = 0;
    var tick_open = false;
    var pending_output: ?o.QueryKey = null;
    var first_state: ?u64 = null;
    var first_count: ?u64 = null;
    var first_phase: ?u64 = null;
    var phase_frame_due = false;
    var acquired_source = false;
    var transport_stage: u8 = 0;
    var old_group: rt.scheduler.Handle = undefined;
    var entered_group: rt.scheduler.Handle = undefined;
    var source_handoffs: usize = 0;
    var accepted_publications: usize = 0;
    var new_requests: usize = 0;
    var pre_admission_reads: usize = 0;
    var pre_admission_ordinal: u64 = 0;
    for (e.acceptance[0..e.acceptance_count]) |event| if (event.acceptance) |accepted| {
        try require(accepted.representation_complete);
        if (accepted.publication != null) {
            try require(accepted.selected != null and accepted.effects.job_released and accepted.effects.pcm_published);
            accepted_publications += 1;
        }
    };
    for (e.reads[0..e.read_count], 0..) |event, i| {
        try require(event.sequence == i + 1 and event.incarnation == terminal.incarnation and event.generation == terminal.generation and event.key.interval_id == interval);
        try require(event.anchors.plan_sequence != 0 and event.anchors.plan_sequence <= e.frontier_count and event.anchors.acceptance_sequence != 0 and event.anchors.acceptance_sequence <= e.acceptance_count);
        const plan_anchor = e.frontier[event.anchors.plan_sequence - 1];
        const acceptance_anchor = e.acceptance[event.anchors.acceptance_sequence - 1];
        try require(plan_anchor.tick_serial == event.key.tick_serial and acceptance_anchor.tick_serial == event.key.tick_serial);
        var plan_ordinal: u64 = 0;
        for (e.frontier[0..event.anchors.plan_sequence]) |peer| if (peer.tick_serial == event.key.tick_serial and peer.kind == .plan_query) {
            plan_ordinal = peer.query_ordinal;
        };
        try require(event.anchors.plan_ordinal == plan_ordinal and event.anchors.acceptance_ordinal == acceptance_anchor.attempt_ordinal);
        if (event.payload == .tick_open) {
            try require(!tick_open and pending_output == null and event.key.tick_serial > tick);
            tick_open = true;
            tick = event.key.tick_serial;
            tick_count += 1;
            ordinal = 0;
            continue;
        }
        try require(tick_open and event.key.tick_serial == tick);
        if (event.payload == .tick_close) {
            try require(event.payload.tick_close == 0 and pending_output == null and !phase_frame_due and transport_stage == 0);
            tick_open = false;
            continue;
        }
        if (event.payload == .query_output) {
            try require(pending_output != null and std.meta.eql(pending_output.?, event.key));
            pending_output = null;
            continue; // Expected readiness result never enters reconstruction.
        }
        if (event.payload == .throughput) {
            const fold = event.payload.throughput;
            var matched: usize = 0;
            for (e.acceptance[0..e.acceptance_count]) |peer| if (peer.tick_serial == event.key.tick_serial) {
                if (peer.acceptance) |accepted| if (accepted.selected) |selected| if (selected.descriptor.job == fold.job) {
                    try require(accepted.actual_worker != null and accepted.effects.job_released and selected.count == fold.count);
                    const worker_state = accepted.actual_worker.?.state;
                    try require(fold.attempted == (fold.elapsed_ns != 0 and worker_state == .ready));
                    try require(accepted.effects.throughput_observation_attempted == fold.attempted);
                    matched += 1;
                };
            };
            try require(matched == 1);
            if (fold.attempted) {
                var actual: f.streaming.prefetch.Throughput = .{ .frames_per_second = fold.before.frames_per_second, .version = fold.before.version };
                actual.observe(fold.count, fold.elapsed_ns) catch return error.InvalidEvidence;
                try require(actual.frames_per_second == fold.after.frames_per_second and actual.version == fold.after.version);
            } else try require(std.meta.eql(fold.before, fold.after));
            continue;
        }
        try require(pending_output == null and event.key.attempt_ordinal == ordinal + 1);
        ordinal += 1;
        switch (event.payload) {
            .invalidation_publication => |publication| {
                try require(tick_count == 1 and ledger_count == 1 and ledgers[0].phase_cursor == 1 and (event.key.phase == @intFromEnum(cw.Phase.prepare) or event.key.phase == @intFromEnum(cw.Phase.publish)));
                try require(sameHandle(publication.identity.target, ledgers[0].block) and sameHandle(publication.identity.plan, ledgers[0].plan) and publication.identity.requested_frame == handoff_frame + f.quantum);
            },
            .query_reads => |read| {
                try require(drive.measurement_count < drive.measurements.len and read.representation_complete and read.error_code == 0 and read.service_error == 0);
                try require(acquired_source and !read.replay_mode and read.attached and read.scanned == f.streaming.release_profile.job_capacity and read.sequence_before == read.sequence_after and read.outer_before == read.outer_after);
                drive.measurements[drive.measurement_count] = .{ .key = event.key, .measurement = read.selected_measurement };
                drive.measurement_count += 1;
                pending_output = event.key;
            },
            .supply => |supply| {
                try require(supply.error_code == 0);
                if (supply.descriptor != null) new_requests += 1;
            },
            .acquisition => |read| {
                try require(drive.acquisition_count < drive.acquisitions.len and read.reached and read.error_code == 0 and (event.key.phase == @intFromEnum(cw.Phase.collect) or ((read.kind == .source_switch or read.kind == .group_terminal) and event.key.phase == @intFromEnum(cw.Phase.prepare))));
                if (phase_frame_due) try require(read.kind == .phase_frame);
                // These are the exact reached transport reads: barAt first
                // acquires old terminal/history, then the entered group's
                // history/terminal, then old history before retirement.
                if (transport_stage != 0) {
                    switch (transport_stage) {
                        1 => {
                            try require(read.kind == .group_terminal);
                            old_group = read.handle;
                        },
                        2 => try require(read.kind == .source_switch and std.meta.eql(read.handle, old_group)),
                        3 => {
                            try require(read.kind == .source_switch and !std.meta.eql(read.handle, old_group));
                            entered_group = read.handle;
                        },
                        4 => try require(read.kind == .group_terminal and std.meta.eql(read.handle, entered_group)),
                        5 => {
                            try require(read.kind == .source_switch and std.meta.eql(read.handle, old_group));
                            acquired_source = true;
                            source_handoffs += 1;
                        },
                        else => return error.InvalidEvidence,
                    }
                    transport_stage = if (transport_stage == 5) 0 else transport_stage + 1;
                }
                drive.acquisitions[drive.acquisition_count] = .{ .key = event.key, .kind = read.kind, .handle = read.handle, .plan = read.plan, .token = read.token, .batch_id = read.batch_id, .content_hash = read.content_hash, .cursor = read.cursor_before, .observed = read.observed, .validation_state = read.validation_state, .first_state = if (read.cell == .cancellation) read.cell.cancellation.first_state else null, .second_state = if (read.cell == .cancellation) read.cell.cancellation.second_state else null };
                drive.acquisition_count += 1;
                switch (read.kind) {
                    .collect_frame, .receipts_frame, .phase_frame => {
                        try require(read.handle.generation == 0 and read.plan == null and read.returned);
                        const late_terminal = first_state != null and first_state.? == @intFromEnum(rt.scheduler.State.acquired) and first_phase != null and first_phase.? == 1;
                        const expected = if (tick_count == 1) handoff_frame else if (tick_count == 7) handoff_end else handoff_frame + f.quantum * @as(u64, if (late_terminal) 2 else 1);
                        try require(read.observed == expected);
                        if (read.kind == .phase_frame) {
                            try require(phase_frame_due);
                            phase_frame_due = false;
                            transport_stage = 1;
                        }
                    },
                    .schedule_result, .schedule_admission, .execution_receipt => {
                        try require(read.plan != null and read.token != null and read.validation_state != null and read.handle.generation != 0 and read.batch_id != 0);
                        var index: ?usize = null;
                        for (ledgers[0..ledger_count], 0..) |ledger, j| if (std.meta.eql(ledger.block, read.handle)) {
                            index = j;
                            break;
                        };
                        if (index == null) {
                            try require(read.kind == .schedule_result and ledger_count < ledgers.len);
                            try publishedBlock(prefix, e, read);
                            ledgers[ledger_count] = .{ .block = read.handle, .plan = read.plan.?, .batch = read.batch_id, .hash = read.content_hash };
                            index = ledger_count;
                            ledger_count += 1;
                        }
                        const ledger = &ledgers[index.?];
                        try require(std.meta.eql(ledger.plan, read.plan.?) and ledger.batch == read.batch_id and std.meta.eql(ledger.hash, read.content_hash));
                        if (read.kind == .execution_receipt) {
                            try require(read.observed <= 2 and read.cursor_before == ledger.receipt_cursor and read.returned == (read.cursor_before < read.observed));
                            try require(read.cursor_after == read.cursor_before + @as(u16, @intFromBool(read.returned)));
                            if (index.? == 1 and tick_count == 6) try require(read.observed == 0 and read.cursor_before == 0 and read.cursor_after == 0);
                            ledger.receipt_cursor = read.cursor_after;
                            if (tick_count == 1) {
                                if (first_count) |count| try require(count == read.observed) else first_count = read.observed;
                            }
                        } else {
                            const before_admission = read.observed == @intFromEnum(rt.scheduler.State.published);
                            if (before_admission) {
                                // The return plan was genuinely published in
                                // tick5. Its next Control tick runs before the
                                // first subsequent Render gate can admit it.
                                try require(index.? == 1 and tick_count == 6 and !read.returned and pre_admission_reads < 2);
                                if (pre_admission_reads == 0) {
                                    try require(read.kind == .schedule_result);
                                    pre_admission_ordinal = event.key.attempt_ordinal;
                                } else try require(read.kind == .schedule_admission and event.key.attempt_ordinal == pre_admission_ordinal + 1);
                                pre_admission_reads += 1;
                            } else if (read.observed != @intFromEnum(rt.scheduler.State.acquired) and read.observed != @intFromEnum(rt.scheduler.State.terminal)) {
                                std.debug.print("unsupported handoff acquisition: tick={d}, ledger={d}, kind={s}, state={d}, validation={any}\n", .{ tick_count, index.?, @tagName(read.kind), read.observed, read.validation_state });
                                return error.InvalidEvidence;
                            }
                            try require(read.validation_state.? == @as(rt.scheduler.State, @enumFromInt(read.observed)) and read.cursor_before == 0 and read.cursor_after == 0);
                            if (read.kind == .schedule_result) {
                                try require(read.returned == (read.observed == @intFromEnum(rt.scheduler.State.terminal)));
                                if (tick_count == 1) {
                                    try require(first_state == null);
                                    first_state = read.observed;
                                }
                            } else try require(read.returned == !before_admission);
                        }
                    },
                    .plan_phase => {
                        try require(read.plan != null and std.meta.eql(read.handle, read.plan.?) and read.token != null and read.observed <= 1);
                        const ledger = for (ledgers[0..ledger_count]) |*item| {
                            if (std.meta.eql(item.plan, read.handle)) break item;
                        } else return error.InvalidEvidence;
                        try require(read.cursor_before == ledger.phase_cursor and read.returned == (read.cursor_before < read.observed));
                        try require(read.cursor_after == read.cursor_before + @as(u16, @intFromBool(read.returned)));
                        if (ledger_count == 2 and sameHandle(read.handle, ledgers[1].plan) and tick_count == 6) try require(read.observed == 0 and read.cursor_before == 0 and read.cursor_after == 0);
                        ledger.phase_cursor = read.cursor_after;
                        phase_frame_due = read.returned;
                        if (tick_count == 1) {
                            if (first_phase) |count| try require(count == read.observed) else first_phase = read.observed;
                        }
                    },
                    .cancellation_result => {
                        try require(tick_count == 2 and ledger_count == 1 and read.plan != null and sameHandle(read.plan.?, ledgers[0].plan) and read.cell == .cancellation and read.cursor_before == 0 and read.cursor_after == 0);
                    },
                    .source_switch, .group_terminal => {
                        try require(read.handle.generation != 0 and read.observed <= 1 and read.returned == (read.observed == 1) and read.cursor_before == 0 and read.cursor_after == 0);
                        if (!read.returned) try require(read.cell == .none);
                        // Durable payloads remain comparison-only. Only their
                        // independently acquired publication bit constrains timing.
                    },
                }
            },
            else => return error.InvalidEvidence,
        }
    }
    try require(!tick_open and tick_count == 7 and ledger_count == 2 and drive.measurement_count == 4 and acquired_source and source_handoffs == 2 and transport_stage == 0 and pre_admission_reads == 2 and new_requests >= 4 and accepted_publications >= 4);
    for (ledgers) |ledger| try require(ledger.receipt_cursor == 2 and ledger.phase_cursor == 1);
    const state = first_state orelse return error.InvalidEvidence;
    const count = first_count orelse return error.InvalidEvidence;
    const phase = first_phase orelse return error.InvalidEvidence;
    drive.cut = if (state == @intFromEnum(rt.scheduler.State.terminal) and count == 2 and phase == 1) .terminal else if (state == @intFromEnum(rt.scheduler.State.acquired) and count == 2 and phase == 1) .phase else if (state == @intFromEnum(rt.scheduler.State.acquired) and phase == 0) switch (count) {
        0 => .empty,
        1 => .first_command,
        2 => .all_commands,
        else => return error.InvalidEvidence,
    } else return error.InvalidEvidence;
    try validateHandoffInvalidation(e, drive.cut);
    return drive;
}

fn sameHandle(x: anytype, y: anytype) bool {
    return x.index == y.index and x.generation == y.generation;
}
fn validateHandoffInvalidation(e: *const Evidence, cut: HandoffCut) !void {
    const should_publish = cut == .phase;
    const Observation = rt.scheduler.render_observation;
    var publication: ?Observation.InvalidationPublication = null;
    var cancellation: ?w.Acquisition = null;
    for (e.reads[0..e.read_count]) |event| {
        if (event.payload == .invalidation_publication) {
            try require(publication == null);
            publication = event.payload.invalidation_publication;
            const value = publication.?;
            try require(value.state_before == 1 and value.queue_published and value.state_published == 2 and value.error_code == 0 and value.write_before == 0 and value.write_after == 1);
            try require(value.identity.target_has_slot and !value.identity.plan_target and !value.identity.emergency_stop_music and value.identity.next_transport_epoch == 0 and value.identity.next_asset_generation == 0);
        } else if (event.payload == .acquisition and event.payload.acquisition.kind == .cancellation_result) {
            try require(cancellation == null);
            cancellation = event.payload.acquisition;
            const value = cancellation.?;
            try require(value.reached and value.error_code == 0 and value.returned and value.observed == 3 and value.cell == .cancellation);
            try require(value.cell.cancellation.first_state == 3 and value.cell.cancellation.second_state == 3 and value.cell.cancellation.released);
        }
    }
    try require((publication != null) == should_publish and (cancellation != null) == should_publish);
    if (publication) |published| {
        const acquired = cancellation.?;
        const identity = published.identity;
        try require(sameHandle(identity.intent, acquired.handle) and sameHandle(identity.target, acquired.cell.cancellation.target) and acquired.plan != null and sameHandle(identity.plan, acquired.plan.?));
        try require(identity.batch_id == acquired.batch_id and std.meta.eql(identity.content_hash, acquired.content_hash));
        const token = acquired.token orelse return error.InvalidEvidence;
        inline for (.{ "context", "plan_id", "plan_epoch", "phase_id", "transport_epoch", "asset_generation" }) |field| try require(@field(identity, field) == @field(token, field).value());
    }
    var read_cursor: u64 = 0;
    var pending: ?Observation.InvalidationPoll = null;
    var pending_frame: u64 = 0;
    var pending_gate: u64 = 0;
    var nonempty: usize = 0;
    var results: usize = 0;
    var empty: usize = 0;
    var polled_gate: u64 = 0;
    for (e.render[0..e.render_count]) |event| switch (event.payload) {
        .invalidation_poll => |poll| {
            try require(pending == null and poll.read_cursor == read_cursor and poll.write_prefix >= poll.read_cursor and poll.write_prefix - poll.read_cursor <= 1);
            polled_gate = event.gate;
            if (poll.identity) |identity| {
                const published = publication orelse return error.InvalidEvidence;
                try require(should_publish and nonempty == 0 and poll.read_cursor == 0 and poll.write_prefix == 1 and event.frame == handoff_frame + f.quantum and std.meta.eql(identity, published.identity));
                nonempty += 1;
                pending = poll;
                pending_frame = event.frame;
                pending_gate = event.gate;
            } else {
                try require(poll.read_cursor == poll.write_prefix);
                empty += 1;
            }
        },
        .invalidation_result => |result| {
            const poll = pending orelse return error.InvalidEvidence;
            try require(event.frame == pending_frame and event.gate == pending_gate);
            try require(result.supported and std.meta.eql(result.identity, poll.identity.?) and result.state.prefix == 1 and result.state.total == 1 and !result.state.cancelled and result.state.acquired == null and result.state.published == null);
            try require(result.finish_read_before == read_cursor and result.finish_read_after == read_cursor + 1 and result.finish_state == 3);
            read_cursor = result.finish_read_after;
            results += 1;
            pending = null;
            // Admission and too_late receipt payloads are withheld outputs;
            // the fresh Render constructs both independently at this gate.
        },
        .gate_end => try require(pending == null and polled_gate == event.gate),
        else => {},
    };
    try require(pending == null and empty >= (handoff_end - handoff_frame) / f.quantum and nonempty == @intFromBool(should_publish) and results == nonempty and read_cursor == @intFromBool(should_publish));
}

const HandoffReadTape = struct {
    input: ?*const HandoffDriving,
    cursor: usize = 0,
    reading: bool = false,
    failed: bool = false,
    fn before(raw: *anyopaque, _: *w.Bridge, event: w.Event) void {
        const self: *HandoffReadTape = @ptrCast(@alignCast(raw));
        if (self.failed or self.reading or self.cursor >= self.input.?.acquisition_count or event.payload != .acquisition) {
            self.failed = true;
            return;
        }
        const expected = self.input.?.acquisitions[self.cursor];
        const actual = event.payload.acquisition;
        if (!std.meta.eql(expected.key, event.key) or expected.kind != actual.kind or !std.meta.eql(expected.handle, actual.handle) or expected.cursor != actual.cursor_before) self.failed = true;
        self.reading = true;
    }
    fn after(raw: *anyopaque, _: *w.Bridge, event: w.Event) void {
        const self: *HandoffReadTape = @ptrCast(@alignCast(raw));
        if (event.payload != .acquisition) return;
        if (self.failed or !self.reading or self.cursor >= self.input.?.acquisition_count) {
            self.failed = true;
            return;
        }
        const expected = self.input.?.acquisitions[self.cursor];
        const actual = event.payload.acquisition;
        if (!actual.reached or actual.error_code != 0 or expected.observed != actual.observed or !std.meta.eql(expected.plan, actual.plan) or !std.meta.eql(expected.token, actual.token) or expected.batch_id != actual.batch_id or !std.meta.eql(expected.content_hash, actual.content_hash)) self.failed = true;
        if (expected.validation_state != actual.validation_state or expected.first_state != (if (actual.cell == .cancellation) actual.cell.cancellation.first_state else null) or expected.second_state != (if (actual.cell == .cancellation) actual.cell.cancellation.second_state else null)) self.failed = true;
        self.cursor += 1;
        self.reading = false;
    }
    fn finish(self: *const HandoffReadTape) !void {
        if (self.failed or self.reading or self.cursor != self.input.?.acquisition_count) return error.InvalidEvidence;
    }
};
fn compareSchedule(expected: *const rt.ScheduleResult, actual: *const rt.ScheduleResult) !void {
    if (expected.count > expected.receipts.len or actual.count > actual.receipts.len or expected.count != actual.count or expected.disposition != actual.disposition or !std.meta.eql(expected.admission, actual.admission) or !std.meta.eql(expected.cancellation, actual.cancellation)) return error.OutputMismatch;
    for (expected.receipts[0..expected.count], actual.receipts[0..actual.count]) |x, y| if (!std.meta.eql(x, y)) return error.OutputMismatch;
}
fn compareHandoff(expected: *const HandoffCapture, actual: *const HandoffCapture) !void {
    try compareHandoffOutputs(expected, actual);
    try compareEvidence(&expected.evidence, &actual.evidence);
}
fn compareHandoffOutputs(expected: *const HandoffCapture, actual: *const HandoffCapture) !void {
    inline for (.{ "source_before", "source_at_poll", "source_after", "source_final", "retained_block", "retained_plan", "next_provisional", "next_final", "next_hash", "next_commands", "next_sequences", "worker_jobs_before", "worker_jobs_after", "cancellation" }) |field| if (!std.meta.eql(@field(expected, field), @field(actual, field))) return error.OutputMismatch;
    try compareSchedule(&expected.first_receipt, &actual.first_receipt);
    try compareSchedule(&expected.next_receipt, &actual.next_receipt);
    for (expected.pcm, actual.pcm) |x, y| {
        var xb: [4]u8 = undefined;
        var yb: [4]u8 = undefined;
        std.mem.writeInt(u32, &xb, @bitCast(x), .little);
        std.mem.writeInt(u32, &yb, @bitCast(y), .little);
        if (!std.mem.eql(u8, &xb, &yb)) return error.OutputMismatch;
    }
}

test "readiness causal receipt acquisition tape reconstructs real target handoff next Planner refill and every PCM byte" {
    for ([_]HandoffCut{ .empty, .first_command, .all_commands, .phase, .terminal }) |cut| {
        const original = try executeChain(.{ .worker = .running, .render = .before_pcm_release }, .{ .read_delay_ns = 50_000 }, null, .{ .cut = cut });
        defer a.destroy(original);
        defer a.destroy(original.handoff.?);
        const prefix = try derivePrefix(&original.evidence, handoff_frame);
        const suffix = try deriveHandoff(&original.evidence, &original.handoff.?.evidence);
        try t.expectEqual(cut, suffix.cut);
        const rebuilt = try executeChain(.{ .worker = .queued, .render = prefix.render }, .{ .read_delay_ns = 150_000 }, &prefix, .{ .cut = suffix.cut, .input = &suffix });
        defer a.destroy(rebuilt);
        defer a.destroy(rebuilt.handoff.?);
        _ = try deriveHandoff(&rebuilt.evidence, &rebuilt.handoff.?.evidence);
        try compare(original, rebuilt);
        try compareHandoff(original.handoff.?, rebuilt.handoff.?);
    }
}

test "readiness causal rejects missing duplicate reordered receipt and seam facts before reconstruction" {
    const original = try executeChain(.{ .worker = .queued, .render = .after_control }, .{}, null, .{ .cut = .first_command });
    defer a.destroy(original);
    defer a.destroy(original.handoff.?);
    _ = try deriveHandoff(&original.evidence, &original.handoff.?.evidence);
    const good = &original.handoff.?.evidence;
    const bad = try a.create(Evidence);
    defer a.destroy(bad);
    var receipt: usize = 0;
    while (good.reads[receipt].payload != .acquisition or good.reads[receipt].payload.acquisition.kind != .execution_receipt) : (receipt += 1) {}
    var phase: usize = receipt;
    while (good.reads[phase].payload != .acquisition or good.reads[phase].payload.acquisition.kind != .plan_phase) : (phase += 1) {}
    var cell: usize = phase;
    while (good.reads[cell].payload != .acquisition or good.reads[cell].payload.acquisition.kind != .group_terminal) : (cell += 1) {}
    bad.* = good.*;
    bad.terminal = null;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    bad.read_count -= 1;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    bad.reads[receipt + 1] = bad.reads[receipt];
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    std.mem.swap(w.Event, &bad.reads[receipt], &bad.reads[phase]);
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    bad.reads[receipt].payload.acquisition.cursor_before += 1;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    bad.reads[receipt].payload.acquisition.observed = 2;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    bad.reads[phase].payload.acquisition.observed = 1;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    bad.reads[cell].payload.acquisition.reached = false;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    bad.reads[receipt].payload.acquisition.handle.generation += 1;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    bad.terminal.?.manifest.initial_observation_sequence += 2;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    bad.terminal.?.manifest.renderer_identity += 1;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    bad.terminal.?.manifest.capture_acquisitions = false;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    var admission: usize = 0;
    while (good.reads[admission].payload != .acquisition or good.reads[admission].payload.acquisition.kind != .schedule_result) : (admission += 1) {}
    bad.* = good.*;
    bad.reads[admission].payload.acquisition.observed = @intFromEnum(rt.scheduler.State.published);
    bad.reads[admission].payload.acquisition.validation_state = .published;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    var not_admitted: usize = admission;
    while (good.reads[not_admitted].payload != .acquisition or good.reads[not_admitted].payload.acquisition.kind != .schedule_admission or good.reads[not_admitted].payload.acquisition.observed != @intFromEnum(rt.scheduler.State.published)) : (not_admitted += 1) {}
    bad.* = good.*;
    bad.reads[not_admitted].payload.acquisition.returned = true;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    bad.reads[not_admitted].payload.acquisition.kind = .schedule_result;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    var later_result: usize = not_admitted;
    while (good.reads[later_result].payload != .acquisition or good.reads[later_result].payload.acquisition.kind != .schedule_result or good.reads[later_result].payload.acquisition.observed != @intFromEnum(rt.scheduler.State.terminal)) : (later_result += 1) {}
    bad.* = good.*;
    bad.reads[later_result].payload.acquisition.observed = @intFromEnum(rt.scheduler.State.published);
    bad.reads[later_result].payload.acquisition.validation_state = .published;
    bad.reads[later_result].payload.acquisition.returned = false;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    // These errors are detected while extracting external inputs, before any
    // fresh owner or handoff exists. An empty but intact tape above is legal.
}

test "readiness causal source clock next plan receipts and PCM stay withheld from the driver" {
    const original = try executeChain(.{ .worker = .queued, .render = .after_control }, .{}, null, .{ .cut = .phase });
    defer a.destroy(original);
    defer a.destroy(original.handoff.?);
    const prefix = try derivePrefix(&original.evidence, handoff_frame);
    const suffix = try deriveHandoff(&original.evidence, &original.handoff.?.evidence);
    const rebuilt = try executeChain(.{ .worker = .queued, .render = prefix.render }, .{}, &prefix, .{ .cut = suffix.cut, .input = &suffix });
    defer a.destroy(rebuilt);
    defer a.destroy(rebuilt.handoff.?);
    try compareHandoff(original.handoff.?, rebuilt.handoff.?);
    const bad = try a.create(HandoffCapture);
    defer a.destroy(bad);
    bad.* = original.handoff.?.*;
    bad.source_after.anchor_render += 1;
    _ = try deriveHandoff(&original.evidence, &bad.evidence);
    try t.expectError(error.OutputMismatch, compareHandoff(bad, rebuilt.handoff.?));
    bad.* = original.handoff.?.*;
    bad.next_final.execute += 1;
    _ = try deriveHandoff(&original.evidence, &bad.evidence);
    try t.expectError(error.OutputMismatch, compareHandoff(bad, rebuilt.handoff.?));
    bad.* = original.handoff.?.*;
    bad.next_receipt.receipts[0].executed_frame += 1;
    _ = try deriveHandoff(&original.evidence, &bad.evidence);
    try t.expectError(error.OutputMismatch, compareHandoff(bad, rebuilt.handoff.?));
    bad.* = original.handoff.?.*;
    bad.pcm[bad.pcm.len - 1] = @bitCast(@as(u32, @bitCast(bad.pcm[bad.pcm.len - 1])) ^ 1);
    _ = try deriveHandoff(&original.evidence, &bad.evidence);
    try t.expectError(error.OutputMismatch, compareHandoff(bad, rebuilt.handoff.?));
}

test "readiness causal completed invalidation opt-in leaves default rejection and engine PCM unchanged" {
    const observed = try executeChain(.{ .worker = .queued, .render = .after_control }, .{}, null, .{ .cut = .phase });
    defer a.destroy(observed);
    defer a.destroy(observed.handoff.?);
    const prefix = try derivePrefix(&observed.evidence, handoff_frame);
    const suffix = try deriveHandoff(&observed.evidence, &observed.handoff.?.evidence);
    const parity: HandoffParityInput = .{ .manifest = suffix.manifest, .cut = suffix.cut, .measurements = suffix.measurements, .measurement_count = suffix.measurement_count };
    const denied = try executeChain(.{ .worker = .queued, .render = prefix.render }, .{}, &prefix, .{ .cut = parity.cut, .unsupported_parity = &parity, .observe_terminal_invalidations = false });
    defer a.destroy(denied);
    defer a.destroy(denied.handoff.?);
    try t.expect(denied.handoff.?.evidence.render_terminal.incomplete);
    try t.expectEqual(rw.Failure.unsupported_invalidation, denied.handoff.?.evidence.render_terminal.failure);
    try t.expect(!denied.handoff.?.evidence.render_terminal.manifest.capture_terminal_invalidations);
    try t.expectError(error.InvalidEvidence, deriveHandoff(&denied.evidence, &denied.handoff.?.evidence));
    try compare(observed, denied);
    try compareHandoffOutputs(observed.handoff.?, denied.handoff.?);
    try t.expect(std.meta.eql(observed.outputs.cleanup, denied.outputs.cleanup));
}

const UnsupportedCancellation = struct {
    receipt: rt.CancellationResult,
    pcm: [f.quantum * 2]f32,
    cleanup: f.Cleanup,
    failure: ?rw.Failure,
};
fn executeUnsupportedCancellation(observed: bool) !UnsupportedCancellation {
    const run = try f.Fixture.create(.{});
    var finished = false;
    defer if (!finished) {
        _ = run.finish() catch unreachable;
    };
    const evidence = try a.create(Evidence);
    defer a.destroy(evidence);
    evidence.* = .{};
    var attached: ?Attached = if (observed) try Attached.initAcquisitions(run, null, true) else null;
    var live = observed;
    defer if (live) attached.?.close(run, evidence) catch unreachable;
    _ = try run.owner.submitV1(run.bank_ref.?, .{ .set_state = .{ .state = f.target_state } });
    try run.pump();
    try run.workerDrain();
    try run.pump();
    const block = run.owner.pending.?.block;
    const intent = (try run.control.cancelSchedule(.{ .target = block, .requested_frame = run.renderer.renderFrame() })) orelse return error.MissingInvalidation;
    // The future target remains unexecuted during ordinary system-lane
    // publication. Neither a fake prefix nor a made-up receipt is installed.
    try run.pump();
    var pcm: [f.quantum * 2]f32 = undefined;
    run.renderer.render(&pcm, f.quantum, 2);
    const result = (try run.control.cancellationResult(intent)) orelse return error.MissingCancellationResult;
    try t.expectEqual(.cancelled, result.receipt.result);
    try t.expectEqual(@as(u32, 0), result.receipt.executed_prefix_count);
    var failure: ?rw.Failure = null;
    if (observed) {
        try attached.?.close(run, evidence);
        live = false;
        try t.expect(evidence.render_terminal.incomplete);
        failure = evidence.render_terminal.failure;
    }
    const cleanup = try run.finish();
    finished = true;
    return .{ .receipt = result, .pcm = pcm, .cleanup = cleanup, .failure = failure };
}
test "readiness causal terminal invalidation opt-in still rejects an actual unexecuted plan cancellation" {
    const observed = try executeUnsupportedCancellation(true);
    const plain = try executeUnsupportedCancellation(false);
    try t.expectEqual(rw.Failure.unsupported_invalidation, observed.failure.?);
    try t.expect(plain.failure == null);
    try t.expect(std.meta.eql(observed.receipt, plain.receipt) and std.meta.eql(observed.cleanup, plain.cleanup));
    for (observed.pcm, plain.pcm) |x, y| try t.expectEqual(@as(u32, @bitCast(x)), @as(u32, @bitCast(y)));
}

test "readiness causal joins completed invalidation publication FIFO phase and cancellation acquisition" {
    const original = try executeChain(.{ .worker = .queued, .render = .after_control }, .{}, null, .{ .cut = .phase });
    defer a.destroy(original);
    defer a.destroy(original.handoff.?);
    const good = &original.handoff.?.evidence;
    _ = try deriveHandoff(&original.evidence, good);
    var publication: usize = 0;
    while (good.reads[publication].payload != .invalidation_publication) : (publication += 1) {}
    var acquired: usize = publication;
    while (good.reads[acquired].payload != .acquisition or good.reads[acquired].payload.acquisition.kind != .cancellation_result) : (acquired += 1) {}
    var poll: usize = 0;
    while (good.render[poll].payload != .invalidation_poll or good.render[poll].payload.invalidation_poll.identity == null) : (poll += 1) {}
    var result: usize = poll;
    while (good.render[result].payload != .invalidation_result) : (result += 1) {}
    const bad = try a.create(Evidence);
    defer a.destroy(bad);
    bad.* = good.*;
    bad.reads[publication].payload.invalidation_publication.write_after += 1;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    bad.reads[publication].payload.invalidation_publication.identity.target.generation += 1;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    bad.reads[publication].payload.invalidation_publication.identity.next_transport_epoch = 2;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    bad.reads[publication].payload.invalidation_publication.identity.emergency_stop_music = true;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    bad.render[poll].payload.invalidation_poll.write_prefix = 0;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    std.mem.swap(rw.Event, &bad.render[poll], &bad.render[result]);
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    bad.render[result] = bad.render[poll];
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    bad.render[result].payload.invalidation_result.state.prefix = 0;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    bad.render[result].payload.invalidation_result.finish_read_after += 1;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    bad.reads[acquired].payload.acquisition.cell.cancellation.first_state = 2;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    bad.reads[acquired].payload.acquisition.cell.cancellation.released = false;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    bad.reads[acquired].payload.acquisition.batch_id += 1;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    bad.reads[acquired].payload.acquisition.content_hash[0] ^= 1;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    bad.reads[acquired].payload.acquisition.token.?.plan_id = @enumFromInt(bad.reads[acquired].payload.acquisition.token.?.plan_id.value() + 1);
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    bad.render[result].frame = handoff_end;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    bad.render[result].gate += 1;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    bad.reads[acquired].anchors.plan_sequence = 1;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    bad.reads[acquired].anchors.acceptance_sequence = 1;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    bad.reads[acquired].anchors.plan_ordinal += 1;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    bad.reads[acquired].anchors.acceptance_ordinal += 1;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    var no_fold: usize = 0;
    while (good.reads[no_fold].payload != .throughput or good.reads[no_fold].payload.throughput.attempted) : (no_fold += 1) {}
    bad.* = good.*;
    bad.reads[no_fold].payload.throughput.attempted = true;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    bad.reads[no_fold].payload.throughput.after.version += 1;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
    bad.* = good.*;
    bad.reads[no_fold].payload.throughput.count += 1;
    try t.expectError(error.InvalidEvidence, deriveHandoff(&original.evidence, bad));
}

test "readiness causal receipt driver bounds and cut are checked before fresh owner creation" {
    var input: HandoffDriving = .{ .manifest = undefined, .cut = .empty };
    input.acquisition_count = input.acquisitions.len + 1;
    try t.expectError(error.InvalidEvidence, executeChain(.{ .worker = .queued, .render = .after_control }, .{}, null, .{ .cut = .empty, .input = &input }));
    input.acquisition_count = 0;
    input.measurement_count = input.measurements.len + 1;
    try t.expectError(error.InvalidEvidence, executeChain(.{ .worker = .queued, .render = .after_control }, .{}, null, .{ .cut = .empty, .input = &input }));
    input.measurement_count = 0;
    try t.expectError(error.InvalidEvidence, executeChain(.{ .worker = .queued, .render = .after_control }, .{}, null, .{ .cut = .phase, .input = &input }));
    var parity: HandoffParityInput = .{ .manifest = undefined, .cut = .phase, .measurements = undefined, .measurement_count = 17 };
    try t.expectError(error.InvalidEvidence, validateHandoffRequest(.{ .cut = .phase, .unsupported_parity = &parity, .observe_terminal_invalidations = false }));
    parity.measurement_count = 0;
    try t.expectError(error.InvalidEvidence, validateHandoffRequest(.{ .cut = .phase, .unsupported_parity = &parity }));
    try t.expectError(error.InvalidEvidence, validateHandoffRequest(.{ .cut = .empty, .input = &input, .observe_terminal_invalidations = false }));
}

// Test-private, finite host storage. The four engine bridge capacities and
// budgets above are unchanged. The canonical spool never contains pointers or
// native struct padding, and is bounded before either replay owner is created.
const long_max_intervals = 32;
const long_max_bytes = 64 * 1024 * 1024;
const long_block_bytes = 1_892_352;
const LongAction = enum(u8) { target, source, worker_drain, tick, render, completion_pin, completed_busy };
const LongEvidence = struct {
    reads: [1024]w.Event = undefined,
    read_count: usize = 0,
    terminal: ?w.Terminal = null,
    frontier: [64]cw.Event = undefined,
    frontier_count: usize = 0,
    frontier_terminal: cw.Terminal = undefined,
    acceptance: [64]sw.Event = undefined,
    acceptance_count: usize = 0,
    acceptance_terminal: sw.Terminal = undefined,
    render: [1024]rw.Event = undefined,
    render_count: usize = 0,
    render_terminal: rw.Terminal = undefined,
};
const LongDriving = struct {
    // Only original external requests, dispatch/publication constraints and
    // keyed external throughput measurements are available to the executor.
    interval_id: u64,
    actions: [64]LongAction = undefined,
    action_count: usize = 0,
    measurements: [32]w.MeasurementFact = undefined,
    measurement_count: usize = 0,
};
const LongTickOutput = struct {
    source: SourceOutput,
    next_plan: u64,
    plan: ?PlanOutput,
    schedule_hash: ?[32]u8,
    commands: [2]?rt.scheduler.CommandIdentity,
    sequences: [2]?u64,
};
const LongOutputs = struct {
    pcm: [1024 * 2]u32 = undefined,
    pcm_count: usize = 0,
    ticks: [4]LongTickOutput = undefined,
    tick_count: usize = 0,
};
const LongHeader = struct {
    ordinal: u32,
    previous_digest: [32]u8,
    frame_before: u64,
    frame_after: u64,
    control_tick_before: u64,
    control_tick_after: u64,
    worker_dispatch_before: u64,
    worker_dispatch_after: u64,
    // These bind only actual observation-ledger positions at a quiescent seam.
    // They are validation metadata; no setter or executor takes this header.
    ledger_before: [32]u8 = @splat(0),
    ledger_after: [32]u8 = @splat(0),
};
const LongBoundary = struct {
    action: u8,
    stage: enum(u8) { render_held, worker_completed, control_done, action_done },
    reads: u16,
    frontier: u16,
    acceptance: u16,
    render: u16,
    worker_job: ?u64 = null,
};
const LongBlock = struct {
    prelude: f.PreludeAcceptance = .{},
    boundaries: [96]LongBoundary = undefined,
    boundary_count: usize = 0,
    action_cursor: usize = 0,
    header: LongHeader = undefined,
    driving: LongDriving = undefined,
    evidence: LongEvidence = .{},
    outputs: LongOutputs = .{},
};

/// Small test-local scalar codec. Internal enum widths are deliberately not a
/// persistence ABI: exhaustive tags use u32; nonexhaustive identities retain
/// their explicit integer tag width, and every other scalar its bit width.
/// This permits bounded internal witness unions without dumping their padding.
const LongEncoder = struct {
    bytes: []u8,
    offset: usize = 0,
    fn put(self: *LongEncoder, value: anytype) error{EvidenceCapacity}!void {
        const T = @TypeOf(value);
        switch (@typeInfo(T)) {
            .int => |info| {
                const width = (info.bits + 7) / 8;
                const U = std.meta.Int(.unsigned, width * 8);
                const Bits = std.meta.Int(.unsigned, info.bits);
                if (self.offset > self.bytes.len or width > self.bytes.len - self.offset) return error.EvidenceCapacity;
                std.mem.writeInt(U, self.bytes[self.offset..][0..width], @as(U, @as(Bits, @bitCast(value))), .little);
                self.offset += width;
            },
            .bool => try self.put(@as(u8, @intFromBool(value))),
            .@"enum" => |info| if (info.is_exhaustive)
                try self.put(@as(u32, @intCast(@intFromEnum(value))))
            else
                try self.put(@as(info.tag_type, @intFromEnum(value))),
            .array => for (value) |v| try self.put(v),
            .@"struct" => |fields| inline for (fields.fields) |field| try self.put(@field(value, field.name)),
            .optional => {
                try self.put(value != null);
                if (value) |v| try self.put(v);
            },
            .@"union" => |fields| {
                const tag = std.meta.activeTag(value);
                try self.put(tag);
                inline for (fields.fields) |field| if (std.mem.eql(u8, @tagName(tag), field.name)) try self.put(@field(value, field.name));
            },
            .void => {},
            else => @compileError("Noncanonical test spool value: " ++ @typeName(T)),
        }
    }
};
const LongDecoder = struct {
    bytes: []const u8,
    offset: usize = 0,
    fn get(self: *LongDecoder, comptime T: type) error{InvalidEvidence}!T {
        return switch (@typeInfo(T)) {
            .int => |info| blk: {
                const width = (info.bits + 7) / 8;
                const U = std.meta.Int(.unsigned, width * 8);
                const Bits = std.meta.Int(.unsigned, info.bits);
                if (self.offset > self.bytes.len or width > self.bytes.len - self.offset) return error.InvalidEvidence;
                const raw = std.mem.readInt(U, self.bytes[self.offset..][0..width], .little);
                self.offset += width;
                const bits = std.math.cast(Bits, raw) orelse return error.InvalidEvidence;
                break :blk @bitCast(bits);
            },
            .bool => switch (try self.get(u8)) {
                0 => false,
                1 => true,
                else => error.InvalidEvidence,
            },
            .@"enum" => |info| blk: {
                if (!info.is_exhaustive) break :blk @enumFromInt(try self.get(info.tag_type));
                const raw = try self.get(u32);
                inline for (info.fields) |field| if (raw == field.value) break :blk @enumFromInt(raw);
                return error.InvalidEvidence;
            },
            .array => |info| blk: {
                var value: T = undefined;
                for (&value) |*item| item.* = try self.get(info.child);
                break :blk value;
            },
            .@"struct" => |info| blk: {
                var value: T = undefined;
                inline for (info.fields) |field| @field(value, field.name) = try self.get(field.type);
                break :blk value;
            },
            .optional => |info| if (try self.get(bool)) try self.get(info.child) else null,
            .@"union" => |info| blk: {
                const tag = try self.get(info.tag_type.?);
                inline for (info.fields) |field| if (std.mem.eql(u8, @tagName(tag), field.name)) break :blk @unionInit(T, field.name, try self.get(field.type));
                return error.InvalidEvidence;
            },
            .void => {},
            else => @compileError("Noncanonical test spool value: " ++ @typeName(T)),
        };
    }
};
fn encodeLong(block: *const LongBlock, bytes: []u8) ![]const u8 {
    var out: LongEncoder = .{ .bytes = bytes };
    try out.put(@as(u32, 0x52434632));
    try out.put(block.header);
    try out.put(@as(u8, @intCast(block.prelude.count)));
    if (block.prelude.count != 0) {
        try out.put(block.prelude.meta);
        try out.put(block.prelude.terminal);
        for (block.prelude.events[0..block.prelude.count]) |event| try out.put(event);
    }
    try out.put(block.driving.interval_id);
    try out.put(@as(u16, @intCast(block.driving.action_count)));
    for (block.driving.actions[0..block.driving.action_count]) |action| try out.put(action);
    try out.put(@as(u8, @intCast(block.boundary_count)));
    for (block.boundaries[0..block.boundary_count]) |boundary| try out.put(boundary);
    // Query measurements are derived from captured reads at preflight, never
    // trusted from a second independently mutable copy in the stored driver.
    inline for (.{ .{ "reads", "read_count" }, .{ "frontier", "frontier_count" }, .{ "acceptance", "acceptance_count" }, .{ "render", "render_count" } }) |names| {
        const count = @field(block.evidence, names[1]);
        try out.put(@as(u16, @intCast(count)));
        for (@field(block.evidence, names[0])[0..count]) |event| try out.put(event);
    }
    try out.put(block.evidence.terminal);
    try out.put(block.evidence.frontier_terminal);
    try out.put(block.evidence.acceptance_terminal);
    try out.put(block.evidence.render_terminal);
    // Comparator section. No field in this section is copied into LongDriving.
    try out.put(@as(u16, @intCast(block.outputs.pcm_count)));
    for (block.outputs.pcm[0..block.outputs.pcm_count]) |bits| try out.put(bits);
    try out.put(@as(u8, @intCast(block.outputs.tick_count)));
    for (block.outputs.ticks[0..block.outputs.tick_count]) |output| try out.put(output);
    return bytes[0..out.offset];
}
fn decodeLong(bytes: []const u8, block: *LongBlock) !void {
    var in: LongDecoder = .{ .bytes = bytes };
    try require(try in.get(u32) == 0x52434632);
    block.* = .{};
    block.header = try in.get(LongHeader);
    block.prelude.count = try in.get(u8);
    try require(block.prelude.count <= block.prelude.events.len);
    if (block.prelude.count != 0) {
        block.prelude.meta = try in.get(f.PreludeMeta);
        block.prelude.terminal = try in.get(sw.Terminal);
        for (block.prelude.events[0..block.prelude.count]) |*event| event.* = try in.get(sw.Event);
    }
    block.driving = .{ .interval_id = try in.get(u64) };
    block.driving.action_count = try in.get(u16);
    try require(block.driving.action_count <= block.driving.actions.len);
    for (block.driving.actions[0..block.driving.action_count]) |*action| action.* = try in.get(LongAction);
    block.boundary_count = try in.get(u8);
    try require(block.boundary_count <= block.boundaries.len);
    for (block.boundaries[0..block.boundary_count]) |*boundary| boundary.* = try in.get(LongBoundary);
    inline for (.{ .{ "reads", "read_count" }, .{ "frontier", "frontier_count" }, .{ "acceptance", "acceptance_count" }, .{ "render", "render_count" } }) |names| {
        const count = try in.get(u16);
        try require(count <= @field(block.evidence, names[0]).len);
        @field(block.evidence, names[1]) = count;
        for (@field(block.evidence, names[0])[0..count]) |*event| event.* = try in.get(@TypeOf(event.*));
    }
    block.evidence.terminal = try in.get(?w.Terminal);
    block.evidence.frontier_terminal = try in.get(cw.Terminal);
    block.evidence.acceptance_terminal = try in.get(sw.Terminal);
    block.evidence.render_terminal = try in.get(rw.Terminal);
    block.outputs.pcm_count = try in.get(u16);
    try require(block.outputs.pcm_count <= block.outputs.pcm.len);
    for (block.outputs.pcm[0..block.outputs.pcm_count]) |*bits| bits.* = try in.get(u32);
    block.outputs.tick_count = try in.get(u8);
    try require(block.outputs.tick_count <= block.outputs.ticks.len);
    for (block.outputs.ticks[0..block.outputs.tick_count]) |*output| output.* = try in.get(LongTickOutput);
    try require(in.offset == bytes.len);
}
const LongSpool = struct {
    const Index = struct { offset: u64, length: usize, digest: [32]u8 };
    temporary: std.testing.TmpDir,
    file: std.Io.File,
    entries: [long_max_intervals]Index = undefined,
    count: usize = 0,
    bytes_written: usize = 0,
    final_digest: [32]u8 = @splat(0),
    cleanup: f.Cleanup = undefined,
    fn init() !LongSpool {
        // Check the actual unchanged native ABI before reserving host storage.
        try t.expect(@sizeOf(w.Event) <= 512 and @sizeOf(rw.Event) <= 512);
        try t.expect(@sizeOf(sw.Event) <= 12_800 and @sizeOf(cw.Event) <= 128);
        try t.expect(long_max_intervals * long_block_bytes <= long_max_bytes);
        var temporary = t.tmpDir(.{});
        errdefer temporary.cleanup();
        const file = try temporary.dir.createFile(t.io, "causal-blocks", .{ .read = true });
        return .{ .temporary = temporary, .file = file };
    }
    fn deinit(self: *LongSpool) void {
        self.file.close(t.io);
        self.temporary.cleanup();
    }
    fn append(self: *LongSpool, block: *const LongBlock, buffer: []u8) !void {
        if (self.count >= self.entries.len or buffer.len > long_block_bytes) return error.EvidenceCapacity;
        try require(block.header.ordinal == self.count and std.meta.eql(block.header.previous_digest, self.final_digest));
        const bytes = try encodeLong(block, buffer);
        if (bytes.len > long_max_bytes - self.bytes_written) return error.EvidenceCapacity;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        try self.file.writePositionalAll(t.io, bytes, self.bytes_written);
        self.entries[self.count] = .{ .offset = self.bytes_written, .length = bytes.len, .digest = digest };
        self.count += 1;
        self.bytes_written += bytes.len;
        self.final_digest = digest;
    }
    fn read(self: *const LongSpool, ordinal: usize, block: *LongBlock, buffer: []u8) !void {
        if (ordinal >= self.count or self.count > self.entries.len) return error.InvalidEvidence;
        const entry = self.entries[ordinal];
        try require(entry.length <= buffer.len and entry.length <= long_block_bytes and entry.offset <= self.bytes_written and entry.length <= self.bytes_written - entry.offset);
        const bytes = buffer[0..entry.length];
        try require(try self.file.readPositionalAll(t.io, bytes, entry.offset) == bytes.len);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        try require(std.meta.eql(entry.digest, digest));
        try decodeLong(bytes, block);
        try require(block.header.ordinal == ordinal);
        const previous = if (ordinal == 0) @as([32]u8, @splat(0)) else self.entries[ordinal - 1].digest;
        try require(std.meta.eql(block.header.previous_digest, previous));
    }
};

const LongCut = struct {
    run: *f.Fixture,
    pcm: [f.quantum * 2]f32 = undefined,
    held: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
    abort: std.atomic.Value(bool) = .init(false),
    pins: usize = 0,
    job: u64 = 0,
    fn wait(self: *LongCut, comptime field: []const u8) bool {
        const begin = std.Io.Clock.awake.now(t.io);
        while (!@field(self, field).load(.acquire)) {
            if (self.abort.load(.acquire)) return false;
            if (begin.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 5 * std.time.ns_per_s) {
                self.abort.store(true, .release);
                return false;
            }
            std.atomic.spinLoopHint();
        }
        return true;
    }
    fn pin(raw: *anyopaque, _: rt.RuntimeRenderer.GroupReleaseObservation) void {
        const self: *LongCut = @ptrCast(@alignCast(raw));
        self.pins += 1;
        // The second voice completion is already release-published. The first
        // pin has genuinely returned and the last group bit is still held.
        if (self.pins != 2) return;
        self.held.store(true, .release);
        _ = self.wait("release");
    }
    fn worker(raw: *anyopaque, stage: f.streaming.stream.WorkerStage, job: u64) void {
        const self: *LongCut = @ptrCast(@alignCast(raw));
        if (stage != .after_completed or self.held.load(.acquire)) return;
        self.job = job;
        self.held.store(true, .release);
        _ = self.wait("release");
    }
    fn render(self: *LongCut) void {
        self.run.renderer.render(&self.pcm, f.quantum, 2);
    }
};
fn longTickOutput(run: *f.Fixture) LongTickOutput {
    var out: LongTickOutput = .{ .source = sourceOutput(run), .next_plan = run.owner.next_plan_id, .plan = null, .schedule_hash = null, .commands = @splat(null), .sequences = @splat(null) };
    if (run.owner.generation.?.scratch_plan) |plan| out.plan = planOutput(plan);
    if (run.owner.pending) |pending| {
        const block = &run.control.scheduled.slots[pending.block.index].block;
        out.schedule_hash = block.content_hash;
        for (block.commands[0..@min(block.count, 2)], 0..) |command, i| {
            out.commands[i] = command.identity;
            out.sequences[i] = command.sequence;
        }
    }
    return out;
}
fn longPump(run: *f.Fixture, attached: ?*Attached, block: *LongBlock) !void {
    if (block.outputs.tick_count == block.outputs.ticks.len) return error.EvidenceCapacity;
    const before = block.evidence.read_count;
    const before_frontier = block.evidence.frontier_count;
    const before_acceptance = block.evidence.acceptance_count;
    try run.pump();
    if (attached) |observer| try observer.drainControl(&block.evidence);
    try t.expect(block.evidence.read_count - before <= w.events_per_tick);
    try t.expect(block.evidence.frontier_count - before_frontier <= cw.slot_capacity);
    try t.expect(block.evidence.acceptance_count - before_acceptance <= sw.slot_capacity);
    block.outputs.ticks[block.outputs.tick_count] = longTickOutput(run);
    block.outputs.tick_count += 1;
}
fn longPcm(block: *LongBlock, pcm: []const f32) !void {
    if (pcm.len > block.outputs.pcm.len - block.outputs.pcm_count) return error.EvidenceCapacity;
    for (pcm) |sample| {
        block.outputs.pcm[block.outputs.pcm_count] = @bitCast(sample);
        block.outputs.pcm_count += 1;
    }
}
fn longBoundary(block: *LongBlock, stage: @FieldType(LongBoundary, "stage"), job: ?u64) !void {
    if (block.boundary_count == block.boundaries.len or block.action_cursor >= block.driving.action_count) return error.EvidenceCapacity;
    block.boundaries[block.boundary_count] = .{ .action = @intCast(block.action_cursor), .stage = stage, .reads = @intCast(block.evidence.read_count), .frontier = @intCast(block.evidence.frontier_count), .acceptance = @intCast(block.evidence.acceptance_count), .render = @intCast(block.evidence.render_count), .worker_job = job };
    block.boundary_count += 1;
}
fn longOperate(run: *f.Fixture, attached: ?*Attached, block: *LongBlock, action: LongAction) !void {
    switch (action) {
        .target => _ = try run.owner.submitV1(run.bank_ref.?, .{ .set_state = .{ .state = f.target_state } }),
        .source => _ = try run.owner.submitV1(run.bank_ref.?, .{ .set_state = .{ .state = f.source_state } }),
        .worker_drain => try run.workerDrain(),
        .tick => try longPump(run, attached, block),
        .render => {
            var pcm: [f.quantum * 2]f32 = undefined;
            const before = block.evidence.render_count;
            run.renderer.render(&pcm, f.quantum, 2);
            if (attached) |observer| try observer.drainRender(&block.evidence);
            try t.expect(block.evidence.render_count - before <= rw.events_per_call);
            try longPcm(block, &pcm);
        },
        .completion_pin => {
            var cut: LongCut = .{ .run = run };
            run.renderer.test_group_release_hook = .{ .context = &cut, .call = LongCut.pin };
            const renderer = try std.Thread.spawn(.{}, LongCut.render, .{&cut});
            var joined = false;
            defer {
                cut.abort.store(true, .release);
                cut.release.store(true, .release);
                if (!joined) renderer.join();
                run.renderer.test_group_release_hook = null;
            }
            if (!cut.wait("held")) return error.InterleaveTimeout;
            if (attached) |observer| try observer.drainRender(&block.evidence);
            try longBoundary(block, .render_held, null);
            try longPump(run, attached, block);
            try longBoundary(block, .control_done, null);
            cut.release.store(true, .release);
            renderer.join();
            joined = true;
            try require(cut.pins == 2 and !cut.abort.load(.acquire));
            if (attached) |observer| try observer.drainRender(&block.evidence);
            try longPcm(block, &cut.pcm);
        },
        .completed_busy => {
            var cut: LongCut = .{ .run = run };
            run.service.test_worker_stage_hook = .{ .context = &cut, .call = LongCut.worker };
            const dispatch = try run.workerDispatch();
            var waited = false;
            defer {
                cut.abort.store(true, .release);
                cut.release.store(true, .release);
                if (!waited) _ = run.workerWait(dispatch) catch false;
                run.service.test_worker_stage_hook = null;
            }
            if (!cut.wait("held")) return error.InterleaveTimeout;
            try require(cut.job != 0);
            try longBoundary(block, .worker_completed, cut.job);
            try longPump(run, attached, block);
            try longBoundary(block, .control_done, cut.job);
            cut.release.store(true, .release);
            try require(try run.workerWait(dispatch));
            waited = true;
            run.worker_jobs += 1;
            try require(!cut.abort.load(.acquire));
        },
    }
    try longBoundary(block, .action_done, null);
    block.action_cursor += 1;
}
fn longFrames(action: LongAction) u64 {
    return if (action == .render or action == .completion_pin) f.quantum else 0;
}
fn longTicks(action: LongAction) usize {
    return if (action == .tick or action == .completion_pin or action == .completed_busy) 1 else 0;
}
fn longCompareOutputs(expected: *const LongOutputs, actual: *const LongOutputs) !void {
    if (expected.pcm_count > expected.pcm.len or actual.pcm_count > actual.pcm.len or expected.pcm_count != actual.pcm_count or expected.tick_count > expected.ticks.len or actual.tick_count > actual.ticks.len or expected.tick_count != actual.tick_count) return error.OutputMismatch;
    for (expected.pcm[0..expected.pcm_count], actual.pcm[0..actual.pcm_count]) |x, y| {
        var xb: [4]u8 = undefined;
        var yb: [4]u8 = undefined;
        std.mem.writeInt(u32, &xb, x, .little);
        std.mem.writeInt(u32, &yb, y, .little);
        if (!std.mem.eql(u8, &xb, &yb)) return error.OutputMismatch;
    }
    for (expected.ticks[0..expected.tick_count], actual.ticks[0..actual.tick_count]) |x, y| if (!std.meta.eql(x, y)) return error.OutputMismatch;
}

// Between ordinary Render gates this fixed driver permits at most three
// serialized Worker drains plus one held Worker completion. Six actual live
// streams and at most one pending job per stream bound new publications by
// 3*6+1=19. The first gate instead has the two real prelude publications and
// one drain (at most eight admissions). This changes no production capacity:
// every call still must fit 64 events; each interval retains all other bounds.
const long_gate_admissions = 19;
const LongLedger = struct {
    const Stream = struct {
        generation: u64 = 0,
        live: bool = false,
        produced: u64 = 0,
        consumed: u64 = 0,
        admitted: u64 = 0,
        accepted_jobs: u32 = 0,
        reused_jobs: u32 = 0,
        write_wraps: u32 = 0,
        consumed_wraps: u32 = 0,
    };
    const Job = struct { handle: o.Handle, id: u64, ordinal: u64, count: u32, reused: bool };
    const Publication = struct { descriptor: f.streaming.visibility.Descriptor, admitted: bool = false, acknowledged: bool = false };
    const Group = struct {
        generation: u64 = 0,
        live: bool = false,
        prepared: bool = false,
        pins_seeded: bool = false,
        mask: u16 = 0,
        completed: u16 = 0,
        returned: u16 = 0,
        voice_count: u16 = 0,
        instances: [16]?rt.scheduler.Handle = @splat(null),
        instance_mask: u16 = 0,
        lease_generations: [16]u64 = @splat(0),
        lease_mask: u16 = 0,
        leases_returned: u16 = 0,
        release_attempt: u64 = 0,
        release_tick: u64 = 0,
        release_ready: bool = false,
        references: ?u16 = null,
        desired_mask: u16 = 0,
    };
    const Instance = struct { generation: u64, reservation: u64, group: rt.scheduler.Handle, ordinal: u16, start_order: ?u64 = null, live: bool = true };
    const Completion = struct { resource: rw.ResourceEvent, consumed: bool = false };
    const ScheduleGroup = struct {
        group: rt.scheduler.Handle,
        command_id: u64,
        input_ordinal: u16,
        returned: bool = false,
    };
    const Preparation = struct {
        attempt: u64,
        tick: u64,
        command_count: u16,
        block: ?rt.scheduler.Handle = null,
        horizon_seen: bool = false,
        retained: [rt.scheduler.commands_per_block]?ScheduleGroup = @splat(null),
        bound: [rt.scheduler.commands_per_block]bool = @splat(false),
    };
    streams: [f.streaming.release_profile.max_streams]Stream = @splat(.{}),
    jobs: [256]?Job = @splat(null),
    job_returned: [256]bool = @splat(false),
    publications: [64]?Publication = @splat(null),
    groups: [64]Group = @splat(.{}),
    instances: [rt.max_instances]?Instance = @splat(null),
    schedule_release: [64]?rt.scheduler.Handle = @splat(null),
    acknowledge_valid: [64]?rt.scheduler.Handle = @splat(null),
    acknowledge_ready: [64]?rt.scheduler.Handle = @splat(null),
    operations: [8]?rt.scheduler.ControlOperation = @splat(null),
    operation_depth: usize = 0,
    operation_last: u64 = 0,
    operation_scan: [8]u16 = @splat(0),
    schedule_attempt: u64 = 0,
    schedule_tick: u64 = 0,
    preparation: ?Preparation = null,
    blocks: [64]?rt.scheduler.Handle = @splat(null),
    block_groups: [64][rt.scheduler.commands_per_block]?ScheduleGroup = @splat(@splat(null)),
    block_command_counts: [64]u16 = @splat(0),
    block_returned: [64]bool = @splat(false),
    block_plans: [64]?rt.scheduler.Handle = @splat(null),
    block_last_generation: [64]u64 = @splat(0),
    plans: [64]?rt.scheduler.Handle = @splat(null),
    plan_block_refs: [64]u16 = @splat(0),
    plan_last_generation: [64]u64 = @splat(0),
    completions: [16]?Completion = @splat(null),
    last_job: u64 = 0,
    pending_fold: ?o.ThroughputFold = null,
    local_measurement: ?o.ReadinessMeasurement = null,
    throughput_folds: u32 = 0,
    throughput_skips: u32 = 0,
    publication_ordinal: ?u64 = null,
    publication_read: ?u64 = null,
    completion_read: ?u64 = null,
    completion_write: ?u64 = null,
    ticks: u64 = 0,
    calls: u64 = 0,
    pcm_frames: u64 = 0,
    worker_busy_constraint: bool = false,
    first_gate: bool = true,
    worker_drains_since_gate: u8 = 0,
    drain_needs_tick: bool = false,
    worker_singles_since_gate: u8 = 0,
    max_live_windows: u8 = 0,
    max_gate_admissions: u32 = 0,
    busy_closes: u32 = 0,
    pinned_releases: u32 = 0,
    stream_returns: u32 = 0,
    stream_reuses: u32 = 0,
    group_returns: u32 = 0,
    group_reuses: u32 = 0,
    block_returns: u32 = 0,
    block_reuses: u32 = 0,
    job_reuses: u32 = 0,
    completed_pops: u32 = 0,
    empty_pops: u32 = 0,
    max_read_tick: u32 = 0,
    max_render_call: u32 = 0,
    max_frontier_tick: u32 = 0,
    max_acceptance_tick: u32 = 0,
    max_read_interval: u32 = 0,
    max_render_interval: u32 = 0,
    max_frontier_interval: u32 = 0,
    max_acceptance_interval: u32 = 0,
    fn digest(self: *const LongLedger) [32]u8 {
        // All ledger fields are owned bounded scalar values. Hashing them is
        // host validation, never an engine state injection or playback input.
        var h = std.crypto.hash.sha2.Sha256.init(.{});
        longHash(&h, self.*);
        var result: [32]u8 = undefined;
        h.final(&result);
        return result;
    }
    fn stream(self: *LongLedger, handle: o.Handle) !*Stream {
        try require(handle.index < self.streams.len and handle.generation != 0);
        const value = &self.streams[handle.index];
        // The two source streams are already alive at the validated prelude.
        // Only a never-seen slot may be seeded by its first genuine read.
        if (value.generation == 0) value.* = .{ .generation = handle.generation, .live = true };
        try require(value.live and value.generation == handle.generation);
        try self.windowBound();
        return value;
    }
    fn windowBound(self: *LongLedger) !void {
        var count: usize = 0;
        for (self.streams) |stream_value| if (stream_value.live) {
            count += 1;
        };
        try require(count <= 6);
        self.max_live_windows = @max(self.max_live_windows, @as(u8, @intCast(count)));
    }
    fn noPending(self: *const LongLedger, handle: o.Handle) !void {
        for (self.jobs) |job| if (job) |pending| try require(!sameHandle(pending.handle, handle));
    }
    fn workerDrainBoundary(self: *LongLedger) !void {
        try require(self.worker_drains_since_gate < (if (self.first_gate) @as(u8, 1) else 3));
        self.worker_drains_since_gate += 1;
        self.drain_needs_tick = true;
    }
    fn gateBudgetBoundary(self: *LongLedger) !void {
        // A completed Worker batch cannot be hidden behind a new gate and
        // then accepted using that gate's fresh three-drain allowance.
        try require(!self.drain_needs_tick);
        self.first_gate = false;
        self.worker_drains_since_gate = 0;
        self.worker_singles_since_gate = 0;
    }
    fn workerSingleBoundary(self: *LongLedger) !void {
        try require(!self.first_gate and self.worker_singles_since_gate == 0);
        self.worker_singles_since_gate = 1;
    }
    fn availability(self: *LongLedger, handle: o.Handle, av: sw.observation.Availability) !void {
        const value = try self.stream(handle);
        if (av.consumed) |consumed| {
            try require(consumed <= f.multi_ring_final_frame + 8192);
            value.consumed = @max(value.consumed, consumed);
            value.consumed_wraps = @intCast(value.consumed / 8192);
        }
        if (av.produced) |produced| {
            try require(produced <= f.multi_ring_final_frame + 8192);
            if (value.accepted_jobs == 0) value.produced = @max(value.produced, produced);
            try require(produced <= value.produced);
        }
    }
    fn accept(self: *LongLedger, event: sw.Event, require_fold: bool) !void {
        if (event.kind == .visibility_poll) try require(event.visibility != null and event.acceptance == null);
        if (event.kind == .acceptance) try require(event.acceptance != null and event.visibility == null);
        if (event.visibility) |visibility| if (visibility.descriptor) |descriptor| {
            try require(visibility.acknowledged and visibility.tail < visibility.read);
            const index: usize = @intCast(descriptor.publication_ordinal % self.publications.len);
            const publication = &(self.publications[index] orelse return error.InvalidEvidence);
            try require(std.meta.eql(publication.descriptor, descriptor) and !publication.acknowledged and publication.admitted);
            var copy = publication.*;
            copy.acknowledged = true;
            self.publications[index] = copy;
        };
        if (event.acceptance) |accepted| {
            try require(accepted.representation_complete and accepted.scanned == f.streaming.release_profile.job_capacity and accepted.job_slots == accepted.scanned);
            if (accepted.selected) |selected| {
                try require(selected.slot < self.jobs.len);
                const job = self.jobs[selected.slot] orelse return error.InvalidEvidence;
                try require(job.id == selected.descriptor.job and sameHandle(job.handle, selected.handle) and job.ordinal == selected.ordinal and job.count == selected.count);
                try self.availability(selected.handle, accepted.availability);
                try require(accepted.effects.job_released == (accepted.accepted != null));
                if (accepted.accepted) |result| {
                    try require(accepted.outcome == .accepted and accepted.effects.job_released and sameHandle(result.handle, selected.handle) and result.input.payload == .worker);
                    const worker = accepted.actual_worker orelse return error.InvalidEvidence;
                    try require(worker.job == job.id and std.meta.eql(worker, result.input.payload.worker));
                    if (require_fold) {
                        // The fold is emitted inside this acceptance call,
                        // before the enclosing acceptance event is published.
                        // Settle that pending observation only at this real
                        // completed-call boundary; do not borrow a later job.
                        const fold = self.pending_fold orelse return error.InvalidEvidence;
                        try require(fold.job == job.id and fold.count == job.count and fold.attempted == (fold.elapsed_ns != 0 and worker.state == .ready) and accepted.effects.throughput_observation_attempted == fold.attempted);
                        self.pending_fold = null;
                    }
                }
                if (accepted.effects.job_released) {
                    self.jobs[selected.slot] = null;
                    self.job_returned[selected.slot] = true;
                }
                if (accepted.publication) |publication| {
                    const value = try self.stream(selected.handle);
                    try require(accepted.effects.pcm_published and accepted.effects.publication_published and accepted.effects.job_released and accepted.ring_capacity == 8192);
                    try require(publication.worker_job == job.id and publication.stream_slot == job.handle.index and publication.stream_generation == job.handle.generation);
                    try require(publication.prefix_start == job.ordinal and publication.prefix_start == value.produced and publication.prefix_end == try longAdd(publication.prefix_start, job.count));
                    try require(accepted.ring_publish.write == publication.prefix_start and accepted.ring_publish.end == publication.prefix_end);
                    const ring_cut = accepted.ring_publish.availability orelse return error.InvalidEvidence;
                    try require(ring_cut.produced == publication.prefix_start and ring_cut.produced >= ring_cut.consumed and ring_cut.produced - ring_cut.consumed <= 8192);
                    try require(ring_cut.consumed <= f.multi_ring_final_frame + 8192 and publication.prefix_end <= f.multi_ring_final_frame + 8192);
                    value.consumed = @max(value.consumed, ring_cut.consumed);
                    value.consumed_wraps = @intCast(value.consumed / 8192);
                    value.produced = publication.prefix_end;
                    value.write_wraps = @intCast(value.produced / 8192);
                    value.accepted_jobs += 1;
                    if (job.reused) value.reused_jobs += 1;
                    if (self.publication_ordinal) |previous| try require(publication.publication_ordinal == try longAdd(previous, 1));
                    self.publication_ordinal = publication.publication_ordinal;
                    const index: usize = @intCast(publication.publication_ordinal % self.publications.len);
                    if (self.publications[index]) |old| try require(old.acknowledged and old.admitted);
                    self.publications[index] = .{ .descriptor = publication };
                }
            }
        }
    }
    fn groupFor(self: *LongLedger, handle: rt.scheduler.Handle) !*Group {
        try require(handle.index < self.groups.len and handle.generation != 0);
        const group = &self.groups[handle.index];
        try require(group.generation == handle.generation);
        return group;
    }
    fn preparingGroup(self: *LongLedger, handle: rt.scheduler.Handle) !*Group {
        try require(handle.index < self.groups.len and handle.generation != 0);
        const group = &self.groups[handle.index];
        if (group.generation != handle.generation) {
            try require(!group.live and group.lease_mask == 0);
            if (group.generation != 0) self.group_reuses += 1;
            group.* = .{ .generation = handle.generation };
        }
        try require(!group.live and !group.prepared);
        return group;
    }
    fn resource(self: *LongLedger, record: rw.ResourceEvent) !void {
        try require(record.group_index < self.groups.len and record.play_index < 16 and record.instance_index < self.instances.len);
        const group = &self.groups[record.group_index];
        if (group.generation == 0) group.* = .{ .generation = record.group_generation, .live = true };
        try require(group.generation == record.group_generation);
        const bit = @as(u16, 1) << @intCast(record.play_index);
        switch (record.kind) {
            .group_pin_publish => {
                try require(group.live and group.prepared and !group.pins_seeded and record.mask_before == 0 and group.voice_count != 0 and group.voice_count <= 16);
                const mask: u16 = @intCast((@as(u32, 1) << @intCast(group.voice_count)) - 1);
                try require(record.mask_after == mask);
                group.mask = mask;
                group.pins_seeded = true;
            },
            .completion_enqueue => {
                try require(record.queue_after == try longAdd(record.queue_write, 1) and record.instance_index < self.instances.len);
                const handle: rt.scheduler.Handle = .{ .index = record.instance_index, .generation = record.instance_generation };
                if (self.instances[record.instance_index] == null) {
                    try require(!group.prepared);
                    self.instances[record.instance_index] = .{ .generation = record.instance_generation, .reservation = record.reservation, .group = .{ .index = record.group_index, .generation = record.group_generation }, .ordinal = record.play_index, .start_order = record.start_order };
                    group.instances[record.play_index] = handle;
                    group.instance_mask |= bit;
                }
                var instance = self.instances[record.instance_index].?;
                try require(instance.live and instance.generation == record.instance_generation and instance.reservation == record.reservation and instance.group.index == record.group_index and instance.group.generation == record.group_generation and instance.ordinal == record.play_index);
                if (instance.start_order) |order| try require(order == record.start_order);
                instance.start_order = record.start_order;
                self.instances[record.instance_index] = instance;
                try require(group.completed & bit == 0);
                if (self.completion_write) |previous| try require(previous == record.queue_write);
                self.completion_write = record.queue_after;
                const index: usize = @intCast(record.queue_write % self.completions.len);
                if (self.completions[index]) |old| try require(old.consumed);
                self.completions[index] = .{ .resource = record };
                group.completed |= bit;
            },
            .group_pin_return => {
                if (!group.pins_seeded) {
                    try require(!group.prepared and record.mask_before != 0);
                    group.mask = record.mask_before;
                    group.voice_count = @intCast(@popCount(record.mask_before));
                    group.pins_seeded = true;
                }
                try require(group.completed & bit != 0 and group.returned & bit == 0 and record.mask_before == group.mask and record.mask_before & bit != 0 and record.mask_after == record.mask_before & ~bit);
                const bound = group.instances[record.play_index] orelse return error.InvalidEvidence;
                try require(bound.index == record.instance_index and bound.generation == record.instance_generation);
                const instance = self.instances[record.instance_index] orelse return error.InvalidEvidence;
                try require(instance.generation == record.instance_generation and instance.reservation == record.reservation and instance.start_order == record.start_order and instance.group.index == record.group_index and instance.group.generation == record.group_generation and instance.ordinal == record.play_index);
                group.returned |= bit;
                group.mask = record.mask_after;
            },
        }
    }
    fn reconcile(self: *LongLedger, record: w.Reconciliation, key: o.QueryKey) !void {
        switch (record.kind) {
            .completion_pop => {
                if (self.completion_read) |previous| try require(record.read_position == previous);
                if (record.present) {
                    try require(record.read_position < record.write_position and record.cursor_after == try longAdd(record.read_position, 1) and self.completion_write != null and record.write_position <= self.completion_write.?);
                    try require(record.returned and record.instance_current == true and record.desired_active == true and record.instance_matches == true and record.release_attempted and record.release_cas == null and record.error_code == 0 and record.start_order != null and record.desired_start_order == record.start_order);
                    try require(record.instance.generation <= std.math.maxInt(u16) and record.instance_state == (@as(u32, 1) << 31) | @as(u32, @intCast(record.instance.generation)));
                    const index: usize = @intCast(record.read_position % self.completions.len);
                    const completion = self.completions[index] orelse return error.InvalidEvidence;
                    try require(!completion.consumed and completion.resource.queue_write == record.read_position and completion.resource.instance_index == record.instance.index and completion.resource.instance_generation == record.instance.generation and record.start_order == completion.resource.start_order);
                    try require(record.reservation == completion.resource.reservation and record.completion_reason == completion.resource.completion_reason and record.instance.index < self.instances.len);
                    var instance = self.instances[record.instance.index] orelse return error.InvalidEvidence;
                    try require(instance.live and instance.generation == record.instance.generation and instance.reservation == record.reservation and instance.start_order == record.start_order);
                    instance.live = false;
                    self.instances[record.instance.index] = instance;
                    var copy = completion;
                    copy.consumed = true;
                    self.completions[index] = copy;
                    self.completed_pops += 1;
                } else {
                    try require(record.read_position == record.write_position and record.cursor_after == record.read_position and !record.returned and !record.release_attempted and record.release_cas == null and record.instance_current == null and record.desired_active == null and record.instance_matches == null and record.instance_state == null and record.start_order == null);
                    self.empty_pops += 1;
                }
                self.completion_read = record.cursor_after;
            },
            .initial_stream_retain => {
                try require(record.returned and record.error_code == 0 and record.ordinal < 16 and record.stream.generation != 0);
                const group = try self.preparingGroup(record.handle);
                const bit = @as(u16, 1) << @intCast(record.ordinal);
                try require(group.lease_mask & bit == 0);
                var found = false;
                for (self.streams, 0..) |stream_value, index| if (stream_value.live and stream_value.generation == record.stream.generation) {
                    try require(!found and (!record.stream_index_known or record.stream.index == index));
                    found = true;
                };
                try require(found);
                group.lease_generations[record.ordinal] = record.stream.generation;
                group.lease_mask |= bit;
            },
            .instance_prepare => {
                try require(record.returned and record.error_code == 0 and record.ordinal < 16 and record.instance.index < self.instances.len and record.instance.generation != 0 and record.reservation != 0);
                const group = try self.preparingGroup(record.handle);
                const bit = @as(u16, 1) << @intCast(record.ordinal);
                try require(group.instance_mask & bit == 0);
                if (self.instances[record.instance.index]) |previous| try require(!previous.live and previous.generation != record.instance.generation and previous.reservation != record.reservation);
                self.instances[record.instance.index] = .{ .generation = record.instance.generation, .reservation = record.reservation, .group = record.handle, .ordinal = record.ordinal };
                group.instances[record.ordinal] = record.instance;
                group.instance_mask |= bit;
            },
            .group_prepare => {
                const group = try self.preparingGroup(record.handle);
                try require(record.returned and record.error_code == 0 and record.voice_count != 0 and record.voice_count <= 16);
                const mask: u16 = @intCast((@as(u32, 1) << @intCast(record.voice_count)) - 1);
                try require(group.lease_mask == mask and group.instance_mask == mask);
                group.voice_count = record.voice_count;
                group.live = true;
                group.prepared = true;
            },
            .group_release => {
                const group = try self.groupFor(record.handle);
                try require(group.live);
                if (record.pin_mask) |mask| {
                    try require(mask == group.mask and !record.returned);
                    group.release_attempt = key.attempt_ordinal;
                    group.release_tick = key.tick_serial;
                    group.release_ready = mask == 0;
                    group.desired_mask = 0;
                    if (mask != 0) {
                        try require(record.error_code == @intFromError(error.DrainPending));
                        self.pinned_releases += 1;
                    }
                } else {
                    try require(record.parent_attempt == group.release_attempt and key.tick_serial == group.release_tick and group.release_ready);
                    if (record.references) |references| {
                        try require(references == 0 and record.error_code == 0);
                        if (group.references) |known| try require(known == references);
                        group.references = references;
                    }
                    if (record.returned) {
                        const mask: u16 = @intCast((@as(u32, 1) << @intCast(group.voice_count)) - 1);
                        try require(record.error_code == 0 and group.mask == 0 and group.completed == group.returned and group.references == 0 and group.desired_mask == mask and group.lease_mask == 0 and group.leases_returned == mask);
                        group.live = false;
                        group.release_ready = false;
                        self.group_returns += 1;
                    }
                }
            },
            .group_desired => {
                const group = try self.groupFor(record.handle);
                try require(group.release_ready and record.parent_attempt == group.release_attempt and key.tick_serial == group.release_tick and record.ordinal < group.voice_count and record.start_scheduled == true and record.desired_active == false and record.error_code == 0);
                const instance_handle = group.instances[record.ordinal] orelse return error.InvalidEvidence;
                try require(sameHandle(instance_handle, record.instance));
                const instance = self.instances[record.instance.index] orelse return error.InvalidEvidence;
                try require(!instance.live and instance.reservation == record.reservation);
                const bit = @as(u16, 1) << @intCast(record.ordinal);
                try require(group.desired_mask & bit == 0);
                group.desired_mask |= bit;
            },
            .initial_stream_return => {
                const group = try self.groupFor(record.handle);
                try require(group.live and group.release_ready and record.returned and record.error_code == 0 and record.ordinal < group.voice_count and record.stream.generation != 0);
                const bit = @as(u16, 1) << @intCast(record.ordinal);
                if (!group.prepared and group.lease_generations[record.ordinal] == 0) {
                    var found = false;
                    for (self.streams) |stream_value| if (stream_value.live and stream_value.generation == record.stream.generation) {
                        found = true;
                    };
                    try require(found);
                    group.lease_generations[record.ordinal] = record.stream.generation;
                    group.lease_mask |= bit;
                }
                try require(group.lease_generations[record.ordinal] == record.stream.generation and group.lease_mask & bit != 0 and group.leases_returned & bit == 0);
                group.lease_mask &= ~bit;
                group.leases_returned |= bit;
            },
            .schedule_prepare => {
                try require(record.error_code == 0 and record.command_count != 0 and record.command_count <= rt.scheduler.commands_per_block);
                if (!record.returned) {
                    try require(self.preparation == null and record.parent_attempt == 0 and record.block == null);
                    self.preparation = .{ .attempt = key.attempt_ordinal, .tick = key.tick_serial, .command_count = record.command_count };
                } else {
                    const pending = self.preparation orelse return error.InvalidEvidence;
                    const block_handle = pending.block orelse return error.InvalidEvidence;
                    const returned_block = record.block orelse return error.InvalidEvidence;
                    try require(record.parent_attempt == pending.attempt and key.tick_serial == pending.tick and record.command_count == pending.command_count and sameHandle(block_handle, record.handle) and sameHandle(returned_block, block_handle));
                    for (pending.retained, pending.bound) |retained, bound| try require((retained != null) == bound);
                    self.block_command_counts[block_handle.index] = pending.command_count;
                    self.preparation = null;
                }
            },
            .schedule_group_retain => {
                var pending = self.preparation orelse return error.InvalidEvidence;
                try require(record.returned and record.error_code == 0 and record.block == null and record.parent_attempt == pending.attempt and key.tick_serial == pending.tick and pending.block == null and !pending.horizon_seen and record.ordinal < pending.command_count and record.input_ordinal == record.ordinal);
                try require(record.handle.index < self.groups.len and record.handle.generation != 0 and pending.retained[record.ordinal] == null);
                const group = &self.groups[record.handle.index];
                // The original, prelude-started group has no prepare record in
                // this interval. Its first actual retain can seed only a clean
                // zero-reference lifetime, never an invented outstanding owner.
                if (group.generation == 0) group.* = .{ .generation = record.handle.generation, .live = true };
                try require(group.live and group.generation == record.handle.generation);
                const before = record.references orelse return error.InvalidEvidence;
                const after = record.references_after orelse return error.InvalidEvidence;
                try require(@as(u32, before) + 1 == after);
                if (group.references) |known| try require(known == before) else try require(before == 0);
                group.references = after;
                pending.retained[record.ordinal] = .{ .group = record.handle, .command_id = record.command_id, .input_ordinal = record.ordinal };
                self.preparation = pending;
            },
            .schedule_group_bind => {
                var pending = self.preparation orelse return error.InvalidEvidence;
                const block_handle = pending.block orelse return error.InvalidEvidence;
                const observed_block = record.block orelse return error.InvalidEvidence;
                const input = record.input_ordinal orelse return error.InvalidEvidence;
                try require(record.returned and record.error_code == 0 and record.parent_attempt == pending.attempt and key.tick_serial == pending.tick and sameHandle(block_handle, observed_block) and input < pending.command_count and record.ordinal < pending.command_count);
                const retained = pending.retained[input] orelse return error.InvalidEvidence;
                try require(!pending.bound[input] and sameHandle(retained.group, record.handle) and retained.command_id == record.command_id and self.block_groups[block_handle.index][record.ordinal] == null);
                pending.bound[input] = true;
                self.block_groups[block_handle.index][record.ordinal] = retained;
                self.preparation = pending;
            },
            .schedule_release => {
                try require(record.handle.index < self.schedule_release.len and record.validation_state == .terminal and record.terminal_state == .terminal and record.invalidation_refs == 0 and record.queue_refs == 0 and record.error_code == 0);
                const live = self.blocks[record.handle.index] orelse return error.InvalidEvidence;
                try require(sameHandle(live, record.handle));
                self.schedule_release[record.handle.index] = record.handle;
                self.schedule_attempt = key.attempt_ordinal;
                self.schedule_tick = key.tick_serial;
            },
            .schedule_group_return => {
                const group = try self.groupFor(record.handle);
                const block_handle = record.block orelse return error.InvalidEvidence;
                try require(block_handle.index < self.blocks.len and record.ordinal < self.block_command_counts[block_handle.index]);
                const released = self.schedule_release[block_handle.index] orelse return error.InvalidEvidence;
                var ownership = self.block_groups[block_handle.index][record.ordinal] orelse return error.InvalidEvidence;
                try require(sameHandle(released, block_handle) and !ownership.returned and sameHandle(ownership.group, record.handle) and ownership.command_id == record.command_id and record.input_ordinal == ownership.input_ordinal);
                try require(record.returned and record.error_code == 0 and record.references != null and record.references.? != 0 and record.references_after != null and @as(u32, record.references_after.?) + 1 == record.references.? and record.parent_attempt == self.schedule_attempt and key.tick_serial == self.schedule_tick);
                try require(group.references == record.references);
                group.references = record.references_after;
                ownership.returned = true;
                self.block_groups[block_handle.index][record.ordinal] = ownership;
            },
            .terminal_scan => {
                try require(record.scanned <= 64 and @as(u32, record.first_slot) + @as(u32, record.scanned) <= rt.scheduler.block_capacity);
            },
        }
    }
    fn lifecycle(self: *LongLedger, event: o.LifecycleRead) !void {
        switch (event) {
            .open => |record| if (record.result) |handle| {
                try require(handle.index < self.streams.len and record.selected_index == handle.index and record.error_code == 0);
                const stream_value = &self.streams[handle.index];
                if (stream_value.generation != 0) {
                    try require(!stream_value.live and stream_value.generation != handle.generation);
                    self.stream_reuses += 1;
                }
                stream_value.* = .{ .generation = handle.generation, .live = true };
                try self.windowBound();
            },
            .close => |record| {
                _ = try self.stream(record.handle);
                try require(record.worker_busy == self.worker_busy_constraint);
                if (record.worker_busy == true) {
                    try require(record.validation.index_in_bounds == null and !record.pending_job_reached and record.visibility_refs == null and record.ring_references == null and record.guard == null and !record.returned);
                    self.busy_closes += 1;
                }
                if (record.worker_busy == false) try require(record.validation.index_in_bounds == true and record.validation.occupied == true and record.validation.generation == record.handle.generation and record.worker_idle_published);
                if (record.guard) |guard| try require(guard == 0); // concurrent guard-busy remains unsupported
                if (record.returned) {
                    for (self.jobs) |job| if (job) |pending| try require(!sameHandle(pending.handle, record.handle));
                    for (self.publications) |publication| if (publication) |pending| {
                        if (pending.descriptor.stream_slot == record.handle.index and pending.descriptor.stream_generation == record.handle.generation) try require(pending.admitted and pending.acknowledged);
                    };
                    for (self.groups) |group| for (group.lease_generations, 0..) |generation, index| {
                        if (generation == record.handle.generation) try require(group.lease_mask & (@as(u16, 1) << @intCast(index)) == 0);
                    };
                    try require(record.worker_busy == false and record.validation.occupied == true and record.validation.generation == record.handle.generation and record.pending_job_reached and record.pending_job == null and record.visibility_refs == 0 and record.ring_references == 0 and record.guard == 0 and record.worker_idle_published and record.stopped_published);
                    self.streams[record.handle.index].live = false;
                    self.stream_returns += 1;
                }
            },
            .window_return => |record| {
                try require(record.handle.index < self.streams.len);
                const value = self.streams[record.handle.index];
                try require(!value.live and value.generation == record.handle.generation);
            },
            else => {},
        }
    }
    fn operationIs(self: *const LongLedger, id: u64, kind: rt.scheduler.ControlOperationKind) !void {
        try require(self.operation_depth != 0);
        const operation = self.operations[self.operation_depth - 1].?;
        try require(operation.operation_id == id and operation.kind == kind);
    }
    fn scheduler(self: *LongLedger, event: rt.scheduler.ControlObservation) !void {
        switch (event) {
            .operation => |record| {
                try require(!record.sequence_exhausted);
                if (record.result) |result| {
                    try require(result == .success and self.operation_depth != 0);
                    const pending = self.operations[self.operation_depth - 1].?;
                    try require(record.operation_id == pending.operation_id and record.parent_operation_id == pending.parent_operation_id and record.kind == pending.kind and std.meta.eql(record.target, pending.target));
                    self.operations[self.operation_depth - 1] = null;
                    self.operation_depth -= 1;
                } else {
                    try require(self.operation_depth < self.operations.len and record.operation_id == try longAdd(self.operation_last, 1));
                    try require(record.parent_operation_id == (if (self.operation_depth == 0) @as(u64, 0) else self.operations[self.operation_depth - 1].?.operation_id));
                    self.operation_scan[self.operation_depth] = 0;
                    self.operations[self.operation_depth] = record;
                    self.operation_depth += 1;
                    self.operation_last = record.operation_id;
                }
            },
            .slot_scan => |record| {
                try require(self.operation_depth != 0 and record.operation_id == self.operations[self.operation_depth - 1].?.operation_id and record.count != 0 and record.count <= rt.scheduler.ControlScan.slots_per_chunk and record.first_slot == self.operation_scan[self.operation_depth - 1]);
                const end = @as(u32, record.first_slot) + @as(u32, record.count);
                try require(end <= rt.scheduler.block_capacity);
                self.operation_scan[self.operation_depth - 1] = @intCast(end);
            },
            .acknowledge_validation => |record| {
                try self.operationIs(record.operation_id, .acknowledge);
                try require(std.meta.eql(self.operations[self.operation_depth - 1].?.target, @as(?rt.scheduler.Handle, record.target)));
                try require(record.target.index < self.blocks.len and record.valid and record.state == .terminal and record.generation == record.target.generation);
                const live = self.blocks[record.target.index] orelse return error.InvalidEvidence;
                try require(sameHandle(live, record.target));
                self.acknowledge_valid[record.target.index] = record.target;
            },
            .acknowledge_terminal => |record| {
                try self.operationIs(record.operation_id, .acknowledge);
                try require(record.block.index < self.blocks.len and record.eligible and record.state == .terminal and record.invalidation_refs == 0 and record.queue_refs == 0);
                const valid = self.acknowledge_valid[record.block.index] orelse return error.InvalidEvidence;
                try require(sameHandle(valid, record.block));
                self.acknowledge_valid[record.block.index] = null;
                self.acknowledge_ready[record.block.index] = record.block;
            },
            .prepared_cancellation => |record| try require(!record.cancelled and !record.terminal_stored),
            .prepare_horizon => |record| {
                try self.operationIs(record.operation_id, .prepare);
                var preparation = self.preparation orelse return error.InvalidEvidence;
                try require(!preparation.horizon_seen and preparation.block == null and record.command_count == preparation.command_count and !record.observation_only);
                preparation.horizon_seen = true;
                self.preparation = preparation;
            },
            .prepared => |record| {
                try self.operationIs(record.operation_id, .prepare);
                try require(record.block.index < self.blocks.len and record.plan.index < self.plans.len and self.blocks[record.block.index] == null and record.block.generation != 0 and record.block.generation != self.block_last_generation[record.block.index]);
                var preparation = self.preparation orelse return error.InvalidEvidence;
                try require(preparation.block == null and preparation.horizon_seen);
                for (self.block_groups[record.block.index]) |ownership| try require(ownership == null);
                preparation.block = record.block;
                self.preparation = preparation;
                self.blocks[record.block.index] = record.block;
                self.block_plans[record.block.index] = record.plan;
                if (self.plans[record.plan.index]) |prior| {
                    try require(record.existing_plan and sameHandle(prior, record.plan));
                } else try require(!record.existing_plan and record.plan.generation != 0 and record.plan.generation != self.plan_last_generation[record.plan.index]);
                try require(@as(u32, self.plan_block_refs[record.plan.index]) + 1 == record.plan_block_refs);
                self.plan_block_refs[record.plan.index] = record.plan_block_refs;
                self.plans[record.plan.index] = record.plan;
                if (self.block_returned[record.block.index]) self.block_reuses += 1;
            },
            .slot_return => |record| {
                try self.operationIs(record.operation_id, .acknowledge);
                try require(record.block.index < self.blocks.len and record.plan.index < self.plans.len);
                const owning_plan = self.block_plans[record.block.index] orelse return error.InvalidEvidence;
                try require(sameHandle(owning_plan, record.plan) and self.plan_block_refs[record.plan.index] == record.plan_block_refs_before);
                self.plan_block_refs[record.plan.index] = record.plan_block_refs_after;
                self.block_plans[record.block.index] = null;
                self.block_last_generation[record.block.index] = record.block.generation;
                const live = self.blocks[record.block.index] orelse return error.InvalidEvidence;
                const released = self.schedule_release[record.block.index] orelse return error.InvalidEvidence;
                const ready = self.acknowledge_ready[record.block.index] orelse return error.InvalidEvidence;
                try require(sameHandle(released, record.block) and sameHandle(ready, record.block));
                self.acknowledge_ready[record.block.index] = null;
                self.schedule_release[record.block.index] = null;
                try require(sameHandle(live, record.block) and record.plan_block_refs_before == @as(u32, record.plan_block_refs_after) + 1);
                for (&self.block_groups[record.block.index]) |*ownership| {
                    if (ownership.*) |retained| try require(retained.returned);
                    ownership.* = null;
                }
                self.block_command_counts[record.block.index] = 0;
                self.blocks[record.block.index] = null;
                self.block_returned[record.block.index] = true;
                self.block_returns += 1;
            },
            .plan_reap => |record| if (record.returned) {
                try self.operationIs(record.operation_id, .reap);
                try require(record.plan.index < self.plans.len and self.plan_block_refs[record.plan.index] == record.block_refs and record.readers_cas_reached and record.readers_cas_failure == null and record.block_refs == 0 and record.intent_refs == 0 and record.transaction_refs == 0 and !record.cancelled and record.executed_count == record.total_phases);
                const live = self.plans[record.plan.index] orelse return error.InvalidEvidence;
                try require(sameHandle(live, record.plan));
                self.plans[record.plan.index] = null;
                self.plan_last_generation[record.plan.index] = record.plan.generation;
            },
        }
    }
};
fn longAdd(left: u64, right: u64) error{InvalidEvidence}!u64 {
    return std.math.add(u64, left, right) catch error.InvalidEvidence;
}
fn longHash(h: *std.crypto.hash.sha2.Sha256, value: anytype) void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .@"union" => |info| {
            const tag = std.meta.activeTag(value);
            hashValue(h, @as(u32, @intCast(@intFromEnum(tag))));
            inline for (info.fields) |field| if (std.mem.eql(u8, @tagName(tag), field.name)) longHash(h, @field(value, field.name));
        },
        .@"struct" => |info| inline for (info.fields) |field| longHash(h, @field(value, field.name)),
        .array => for (value) |item| longHash(h, item),
        .optional => {
            hashValue(h, value != null);
            if (value) |inner| longHash(h, inner);
        },
        .void => {},
        .@"enum" => |info| if (info.is_exhaustive)
            hashValue(h, @as(u32, @intCast(@intFromEnum(value))))
        else
            longHash(h, @as(info.tag_type, @intFromEnum(value))),
        .int => |info| {
            var bytes: [(info.bits + 7) / 8]u8 = undefined;
            var encoder: LongEncoder = .{ .bytes = &bytes };
            encoder.put(value) catch unreachable;
            h.update(&bytes);
        },
        .bool => hashValue(h, value),
        else => @compileError("Noncanonical test ledger hash: " ++ @typeName(T)),
    }
}

const LongValidation = struct {
    ledger: LongLedger = .{},
    previous: ?w.Terminal = null,
    previous_control_tick: u64 = 0,
    previous_worker_dispatch: u64 = 0,
    intervals: usize = 0,
    fn block(self: *LongValidation, value: *LongBlock, check_ledger: bool) !void {
        const e = &value.evidence;
        try require(e.read_count <= e.reads.len and e.render_count <= e.render.len and e.frontier_count <= e.frontier.len and e.acceptance_count <= e.acceptance.len);
        const closed = e.terminal orelse return error.InvalidEvidence;
        const m = closed.manifest;
        try validateManifestJoin(e);
        try require(peerEqual(e.frontier_terminal, m.control_frontier) and peerEqual(e.acceptance_terminal, m.stream_acceptance));
        try require(e.render_terminal.final_frame == closed.final_frame and e.render_terminal.final_gate == closed.final_gate and e.render_terminal.final_call_sequence == closed.final_call_sequence);
        try require(value.header.ordinal == self.intervals and value.driving.interval_id == interval + 100 + self.intervals and m.interval_id == value.driving.interval_id);
        try require(m.initial_frame <= std.math.maxInt(u64) - 1024 and m.initial_call_sequence <= std.math.maxInt(u64) - 64 and m.initial_gate <= std.math.maxInt(u64) - 32 and m.initial_observation_sequence <= std.math.maxInt(u64) - 64);
        try require(m.capture_reconciliation and m.capture_acquisitions and e.render_terminal.manifest.capture_reconciliation and e.render_terminal.manifest.capture_terminal_invalidations);
        try require(!closed.incomplete and closed.failure == .none and closed.dropped_events == 0 and closed.events_attempted == e.read_count and closed.events_published == e.read_count);
        try require(!e.render_terminal.incomplete and !e.frontier_terminal.incomplete and !e.acceptance_terminal.incomplete);
        try require(e.frontier_terminal.failure == .none and e.acceptance_terminal.failure == .none and e.render_terminal.failure == .none);
        try require(e.frontier_terminal.dropped_events == 0 and e.acceptance_terminal.dropped_events == 0 and e.frontier_terminal.ticks_failed == 0 and e.acceptance_terminal.ticks_failed == 0 and e.render_terminal.refused_events == 0 and !e.render_terminal.suppressed_work);
        try require(e.frontier_terminal.ticks_opened == e.frontier_terminal.ticks_closed and e.acceptance_terminal.ticks_opened == e.acceptance_terminal.ticks_closed);
        try require(e.frontier_terminal.reason == .owner_boundary and e.acceptance_terminal.reason == .owner_boundary and e.render_terminal.reason == .host_quiescent);
        try require(e.frontier_terminal.events_attempted == e.frontier_count and e.frontier_terminal.events_published == e.frontier_count and e.acceptance_terminal.events_attempted == e.acceptance_count and e.acceptance_terminal.events_published == e.acceptance_count and e.render_terminal.events_attempted == e.render_count and e.render_terminal.events_published == e.render_count);
        try require(closed.ticks_opened == closed.ticks_closed and closed.ticks_closed <= 4 and e.frontier_terminal.ticks_closed == closed.ticks_closed and e.acceptance_terminal.ticks_closed == closed.ticks_closed);
        try require(value.header.frame_before == m.initial_frame and value.header.frame_after == closed.final_frame and closed.final_frame >= m.initial_frame and closed.final_frame - m.initial_frame <= 1024);
        try require(value.header.control_tick_after == try longAdd(value.header.control_tick_before, closed.ticks_closed) and value.header.worker_dispatch_after >= value.header.worker_dispatch_before);
        if (self.previous) |prior| {
            const old = prior.manifest;
            try require(closed.incarnation != prior.incarnation or closed.generation != prior.generation);
            inline for (.{ "renderer_identity", "music_handle_incarnation", "music_context", "transport_epoch", "asset_generation", "bank_hash", "profile_hash" }) |field| try require(std.meta.eql(@field(old, field), @field(m, field)));
            try require(old.control_frontier.owner_identity == m.control_frontier.owner_identity and old.stream_acceptance.owner_identity == m.stream_acceptance.owner_identity);
            try require(m.initial_frame == prior.final_frame and m.initial_call_sequence == prior.final_call_sequence and m.initial_gate == prior.final_gate and m.initial_observation_sequence == prior.final_observation_sequence);
            try require((old.render_incarnation != m.render_incarnation or old.render_generation != m.render_generation) and (old.control_frontier.incarnation != m.control_frontier.incarnation or old.control_frontier.generation != m.control_frontier.generation) and (old.stream_acceptance.incarnation != m.stream_acceptance.incarnation or old.stream_acceptance.generation != m.stream_acceptance.generation));
            try require(value.header.control_tick_before == self.previous_control_tick and value.header.worker_dispatch_before == self.previous_worker_dispatch);
        } else try require(m.initial_frame == f.prelude_frames);
        if (check_ledger) try require(std.meta.eql(value.header.ledger_before, self.ledger.digest()));
        if (self.intervals == 0) {
            try validateLongPrelude(&value.prelude, m, value.header, &self.ledger);
        } else try require(value.prelude.count == 0);
        var action_frames: u64 = 0;
        var action_ticks: usize = 0;
        try require(value.driving.action_count <= value.driving.actions.len);
        for (value.driving.actions[0..value.driving.action_count]) |action| {
            action_frames += longFrames(action);
            action_ticks += longTicks(action);
        }
        try require(action_frames == closed.final_frame - m.initial_frame and action_ticks == closed.ticks_closed and value.outputs.pcm_count == action_frames * 2 and value.outputs.tick_count == action_ticks);
        var call_open = false;
        var call_events: u32 = 0;
        var calls: u64 = 0;
        var call_sequence = m.initial_call_sequence;
        var gate_admissions: u32 = 0;
        var gate_frontier: ?u64 = null;
        var gate_empty = false;
        var gate_open = false;
        var gate_finished = false;
        // Resource publications precede their acquiring queue-prefix proof.
        // The two producer streams remain separate; no global timestamp sort.
        for (e.render[0..e.render_count], 0..) |event, i| {
            try require(event.sequence == i + 1 and event.incarnation == m.render_incarnation and event.generation == m.render_generation);
            if (event.payload == .call_begin) {
                try require(!call_open and event.payload.call_begin.valid and event.payload.call_begin.requested_frames == f.quantum and event.payload.call_begin.channels == 2);
                try require(calls < 32);
                call_open = true;
                gate_open = false;
                gate_finished = false;
                call_events = 0;
                call_sequence += 1;
            }
            try require(call_open and event.render_call_sequence == call_sequence);
            call_events += 1;
            if (event.payload == .gate_begin) {
                try require(!gate_open and !gate_finished);
                gate_admissions = 0;
                gate_frontier = null;
                gate_empty = false;
                gate_open = true;
            }
            if (event.payload == .gate_end) {
                try require(gate_open and gate_frontier != null and gate_empty);
                gate_open = false;
                gate_finished = true;
            }
            if (event.payload == .resource) {
                const resource = event.payload.resource;
                try require(resource.context == m.music_context and resource.bank_generation == m.asset_generation and resource.group_generation != 0);
                try require(resource.substage == (if (gate_open) rw.CallSubstage.in_gate else if (gate_finished) rw.CallSubstage.after_gate else rw.CallSubstage.before_gate));
            }
            if (event.payload == .frontier) {
                try require(gate_open and gate_frontier == null and !gate_empty);
                gate_frontier = event.payload.frontier.value;
            }
            if (event.payload == .stream_attempt) {
                const observed_attempt = event.payload.stream_attempt;
                try require(gate_open and !gate_empty and gate_frontier != null and observed_attempt.frontier == gate_frontier.? and observed_attempt.error_code == 0);
                if (observed_attempt.result == .empty) {
                    try require(observed_attempt.read == observed_attempt.frontier and observed_attempt.head == null and observed_attempt.descriptor == null and !observed_attempt.effects.read_advanced and !observed_attempt.effects.visible_advanced);
                    gate_empty = true;
                } else try require(observed_attempt.result == .admitted);
            }
            if (event.payload == .stream_attempt and event.payload.stream_attempt.result == .admitted) {
                gate_admissions += 1;
                if (gate_admissions > long_gate_admissions) {
                    var actual_admissions: usize = 0;
                    var actual_events: usize = 0;
                    for (e.render[0..e.render_count]) |observed_event| if (observed_event.render_call_sequence == event.render_call_sequence) {
                        actual_events += 1;
                        if (observed_event.payload == .stream_attempt and observed_event.payload.stream_attempt.result == .admitted) actual_admissions += 1;
                    };
                    std.debug.print("multi-ring admission bound: interval={d} call={d} frame={d} actual-admissions={d} actual-call-events={d} limits={d}/{d}\n", .{ value.header.ordinal, event.render_call_sequence, m.initial_frame + calls * f.quantum, actual_admissions, actual_events, long_gate_admissions, rw.events_per_call });
                    for (e.render[0..e.render_count]) |observed_event| if (observed_event.render_call_sequence == event.render_call_sequence and observed_event.payload == .stream_attempt and observed_event.payload.stream_attempt.result == .admitted) {
                        if (observed_event.payload.stream_attempt.descriptor) |descriptor| std.debug.print("  admission: stream={d}/{d} job={d} publication={d} prefix=[{d},{d})\n", .{ descriptor.stream_slot, descriptor.stream_generation, descriptor.worker_job, descriptor.publication_ordinal, descriptor.prefix_start, descriptor.prefix_end });
                    };
                }
                try require(gate_admissions <= long_gate_admissions);
                self.ledger.max_gate_admissions = @max(self.ledger.max_gate_admissions, gate_admissions);
            }
            if (event.payload == .call_end) {
                try require(event.payload.call_end.completed and event.payload.call_end.error_code == 0 and event.payload.call_end.frame_end == m.initial_frame + (calls + 1) * f.quantum and call_events <= rw.events_per_call);
                call_open = false;
                call_sequence += 1;
                calls += 1;
                self.ledger.max_render_call = @max(self.ledger.max_render_call, call_events);
            }
        }
        try require(!call_open and calls * f.quantum == action_frames and calls == e.render_terminal.calls_opened and calls == e.render_terminal.calls_closed and call_sequence == closed.final_call_sequence and closed.final_gate == m.initial_gate + calls and closed.final_observation_sequence == m.initial_observation_sequence + 2 * calls);
        var acceptance_cursor: usize = 0;
        var tick_events: u32 = 0;
        var tick_queries: u32 = 0;
        var open = false;
        var tick: u64 = 0;
        var tick_count: usize = 0;
        var query_output: ?o.QueryKey = null;
        value.driving.measurement_count = 0;
        var reads_cursor: usize = 0;
        var render_cursor: usize = 0;
        var frontier_cursor: usize = 0;
        var action_cursor: usize = 0;
        var cut_stage: u8 = 0;
        var held_group: ?rt.scheduler.Handle = null;
        var held_mask: u16 = 0;
        var completion_closed = false;
        var attempt: u64 = 0;
        try require(value.boundary_count <= value.boundaries.len);
        for (value.boundaries[0..value.boundary_count]) |boundary| {
            try require(action_cursor < value.driving.action_count and boundary.action == action_cursor);
            const action = value.driving.actions[action_cursor];
            try require(boundary.reads >= reads_cursor and boundary.reads <= e.read_count and boundary.acceptance >= acceptance_cursor and boundary.acceptance <= e.acceptance_count and boundary.frontier >= frontier_cursor and boundary.frontier <= e.frontier_count and boundary.render >= render_cursor and boundary.render <= e.render_count);
            const control_advances = boundary.reads != reads_cursor or boundary.acceptance != acceptance_cursor or boundary.frontier != frontier_cursor;
            const render_advances = boundary.render != render_cursor;
            try require(!(control_advances and render_advances));
            switch (boundary.stage) {
                .render_held => {
                    try require(action == .completion_pin and cut_stage == 0 and render_advances and !control_advances and boundary.worker_job == null);
                    cut_stage = 1;
                },
                .worker_completed => {
                    try require(action == .completed_busy and cut_stage == 0 and !render_advances and !control_advances and boundary.worker_job != null);
                    var found = false;
                    for (self.ledger.jobs) |job| if (job) |live_job| {
                        found = found or live_job.id == boundary.worker_job.?;
                    };
                    try require(found);
                    try self.ledger.workerSingleBoundary();
                    self.ledger.worker_busy_constraint = true;
                    cut_stage = 1;
                },
                .control_done => {
                    try require((action == .completion_pin or action == .completed_busy) and cut_stage == 1 and control_advances and !render_advances);
                    cut_stage = 2;
                },
                .action_done => {
                    if (action == .completion_pin or action == .completed_busy) try require(cut_stage == 2);
                    if (action == .tick) try require(control_advances and !render_advances);
                    if (action == .render) try require(render_advances and !control_advances);
                    if (action == .target or action == .source or action == .worker_drain or action == .completed_busy) try require(!control_advances and !render_advances);
                    if (action == .worker_drain) try self.ledger.workerDrainBoundary();
                    self.ledger.worker_busy_constraint = false;
                    cut_stage = 0;
                    action_cursor += 1;
                },
            }
            while (render_cursor < boundary.render) : (render_cursor += 1) {
                const event = e.render[render_cursor];
                if (event.payload == .frontier) try require(self.ledger.publication_ordinal == event.payload.frontier.value);
                if (event.payload == .gate_end) {
                    // Only a proven empty acquired frontier clears the gap's
                    // Worker budget. No blocked/unobserved carry is discarded.
                    try require(self.ledger.publication_read == self.ledger.publication_ordinal);
                    for (self.ledger.publications) |publication| if (publication) |pending| try require(pending.admitted);
                    try self.ledger.gateBudgetBoundary();
                }
                if (event.payload == .resource) try self.ledger.resource(event.payload.resource);
                if (event.payload == .stream_attempt) {
                    const stream_attempt = event.payload.stream_attempt;
                    if (self.ledger.publication_read) |read| try require(stream_attempt.read == read);
                    if (stream_attempt.descriptor) |descriptor| {
                        try require(descriptor.publication_ordinal == try longAdd(stream_attempt.read, 1));
                        self.ledger.publication_read = descriptor.publication_ordinal;
                        const index: usize = @intCast(descriptor.publication_ordinal % self.ledger.publications.len);
                        var publication = self.ledger.publications[index] orelse return error.InvalidEvidence;
                        try require(std.meta.eql(publication.descriptor, descriptor));
                        try require(stream_attempt.result == .admitted and !publication.admitted and stream_attempt.effects.read_advanced and stream_attempt.effects.visible_advanced);
                        publication.admitted = true;
                        self.ledger.publications[index] = publication;
                        const stream_value = try self.ledger.stream(.{ .index = descriptor.stream_slot, .generation = descriptor.stream_generation });
                        try require(descriptor.prefix_start == stream_value.admitted);
                        stream_value.admitted = descriptor.prefix_end;
                    } else {
                        try require(stream_attempt.result == .empty and stream_attempt.read == stream_attempt.frontier);
                        self.ledger.publication_read = stream_attempt.read;
                    }
                }
            }
            if (boundary.stage == .render_held) {
                try require(boundary.render != 0);
                const last = e.render[boundary.render - 1];
                try require(last.payload == .resource and last.payload.resource.kind == .completion_enqueue);
                const resource = last.payload.resource;
                held_group = .{ .index = resource.group_index, .generation = resource.group_generation };
                const group = try self.ledger.groupFor(held_group.?);
                held_mask = group.mask;
                try require(held_mask != 0 and group.completed == group.instance_mask and group.returned != group.completed);
            }
            while (reads_cursor < boundary.reads) : (reads_cursor += 1) {
                const i = reads_cursor;
                const event = e.reads[i];
                try require(event.sequence == i + 1 and event.incarnation == closed.incarnation and event.generation == closed.generation and event.key.interval_id == m.interval_id);
                try require(event.anchors.acceptance_sequence <= boundary.acceptance and event.anchors.plan_sequence <= boundary.frontier);
                while (acceptance_cursor < event.anchors.acceptance_sequence) : (acceptance_cursor += 1) try self.ledger.accept(e.acceptance[acceptance_cursor], true);
                if (event.payload == .tick_open) {
                    try require(!open and event.key.tick_serial > tick and query_output == null);
                    open = true;
                    tick = event.key.tick_serial;
                    tick_events = 0;
                    tick_queries = 0;
                    completion_closed = false;
                    attempt = 0;
                    tick_count += 1;
                }
                try require(open and event.key.tick_serial == tick);
                tick_events += 1;
                if (event.payload != .tick_open and event.payload != .tick_close and event.payload != .throughput and event.payload != .query_output) {
                    try require(event.key.attempt_ordinal == try longAdd(attempt, 1));
                    attempt = event.key.attempt_ordinal;
                }
                if (event.payload == .reconciliation and event.payload.reconciliation.kind == .completion_pop) {
                    try require(!completion_closed);
                    if (!event.payload.reconciliation.present) completion_closed = true;
                } else if (event.payload != .tick_open) try require(completion_closed);
                switch (event.payload) {
                    .query_reads => |read| {
                        try require(query_output == null and read.representation_complete and read.error_code == 0 and value.driving.measurement_count < value.driving.measurements.len);
                        if (read.has(.measurement)) {
                            if (self.ledger.local_measurement) |previous_measurement| try require(std.meta.eql(previous_measurement, read.local_measurement));
                            self.ledger.local_measurement = read.local_measurement;
                        }
                        value.driving.measurements[value.driving.measurement_count] = .{ .key = event.key, .measurement = read.selected_measurement };
                        value.driving.measurement_count += 1;
                        tick_queries += 1;
                        query_output = event.key;
                    },
                    .query_output => {
                        try require(query_output != null and std.meta.eql(query_output.?, event.key));
                        query_output = null;
                    },
                    .supply => |supply| {
                        try require(supply.error_code == 0);
                        try self.ledger.availability(event.key.handle, supply.availability);
                        if (supply.descriptor) |descriptor| {
                            const slot = supply.job_slot orelse return error.InvalidEvidence;
                            try require(slot < self.ledger.jobs.len and self.ledger.jobs[slot] == null and descriptor.job > self.ledger.last_job and supply.result_job == descriptor.job and supply.count != 0);
                            const value_stream = try self.ledger.stream(event.key.handle);
                            try self.ledger.noPending(event.key.handle);
                            try require(supply.ordinal == value_stream.produced);
                            const reused = self.ledger.job_returned[slot];
                            if (reused) self.ledger.job_reuses += 1;
                            self.ledger.jobs[slot] = .{ .handle = event.key.handle, .id = descriptor.job, .ordinal = supply.ordinal, .count = supply.count, .reused = reused };
                            self.ledger.last_job = descriptor.job;
                        }
                    },
                    .throughput => |fold| {
                        try require(self.ledger.pending_fold == null and fold.count != 0);
                        var found = false;
                        for (self.ledger.jobs) |job| if (job) |live_job| {
                            if (live_job.id == fold.job) {
                                try require(!found and live_job.count == fold.count);
                                found = true;
                            }
                        };
                        try require(found);
                        if (self.ledger.local_measurement) |previous_measurement| try require(std.meta.eql(previous_measurement, fold.before));
                        var throughput: f.streaming.prefetch.Throughput = .{ .frames_per_second = fold.before.frames_per_second, .version = fold.before.version };
                        if (fold.attempted) {
                            try require(fold.elapsed_ns != 0);
                            // Match the real ignored InvalidMeasurement result
                            // (for example, an exhausted measurement version).
                            throughput.observe(fold.count, fold.elapsed_ns) catch {};
                            self.ledger.throughput_folds += 1;
                        } else self.ledger.throughput_skips += 1;
                        try require(throughput.version == fold.after.version and throughput.frames_per_second == fold.after.frames_per_second);
                        self.ledger.local_measurement = fold.after;
                        self.ledger.pending_fold = fold;
                    },
                    .reconciliation => |record| try self.ledger.reconcile(record, event.key),
                    .stream_lifecycle => |record| try self.ledger.lifecycle(record),
                    .scheduler_control => |record| try self.ledger.scheduler(record),
                    .tick_close => {
                        try require(query_output == null and event.payload.tick_close == 0 and tick_queries <= 8 and tick_events <= w.events_per_tick);
                        self.ledger.max_read_tick = @max(self.ledger.max_read_tick, tick_events);
                        self.ledger.drain_needs_tick = false;
                        open = false;
                    },
                    else => {},
                }
            }
            while (acceptance_cursor < boundary.acceptance) : (acceptance_cursor += 1) try self.ledger.accept(e.acceptance[acceptance_cursor], true);
            frontier_cursor = boundary.frontier;
            if (action == .completion_pin and boundary.stage == .control_done) {
                const group = try self.ledger.groupFor(held_group orelse return error.InvalidEvidence);
                try require(group.mask == held_mask and self.ledger.completion_read == self.ledger.completion_write);
            }
            if (action == .completion_pin and boundary.stage == .action_done) {
                const group = try self.ledger.groupFor(held_group orelse return error.InvalidEvidence);
                try require(group.mask == 0 and group.returned == group.completed);
                held_group = null;
            }
        }
        try require(action_cursor == value.driving.action_count and cut_stage == 0 and reads_cursor == e.read_count and render_cursor == e.render_count and acceptance_cursor == e.acceptance_count and frontier_cursor == e.frontier_count);
        try require(!open and query_output == null and tick_count == action_ticks and self.ledger.operation_depth == 0 and self.ledger.preparation == null and self.ledger.pending_fold == null);
        inline for (.{ .{ "frontier", "frontier_count", "max_frontier_tick" }, .{ "acceptance", "acceptance_count", "max_acceptance_tick" } }) |names| {
            var count: u32 = 0;
            for (@field(e, names[0])[0..@field(e, names[1])], 0..) |event, i| {
                try require(event.sequence == i + 1 and peerEqual(event, if (comptime std.mem.eql(u8, names[0], "frontier")) m.control_frontier else m.stream_acceptance));
                if (event.kind == .tick_open) count = 0;
                count += 1;
                if (event.kind == .tick_close) @field(self.ledger, names[2]) = @max(@field(self.ledger, names[2]), count);
            }
        }
        for (self.ledger.publications) |publication| if (publication) |p| if (p.acknowledged) try require(p.admitted);
        self.ledger.ticks += action_ticks;
        self.ledger.calls += calls;
        self.ledger.pcm_frames += action_frames;
        self.ledger.max_read_interval = @max(self.ledger.max_read_interval, @as(u32, @intCast(e.read_count)));
        self.ledger.max_render_interval = @max(self.ledger.max_render_interval, @as(u32, @intCast(e.render_count)));
        self.ledger.max_frontier_interval = @max(self.ledger.max_frontier_interval, @as(u32, @intCast(e.frontier_count)));
        self.ledger.max_acceptance_interval = @max(self.ledger.max_acceptance_interval, @as(u32, @intCast(e.acceptance_count)));
        if (check_ledger) try require(std.meta.eql(value.header.ledger_after, self.ledger.digest()));
        self.previous = closed;
        self.previous_control_tick = value.header.control_tick_after;
        self.previous_worker_dispatch = value.header.worker_dispatch_after;
        self.intervals += 1;
    }
    fn finish(self: *const LongValidation) !void {
        const previous = self.previous orelse return error.InvalidEvidence;
        try require(self.intervals <= long_max_intervals and previous.final_frame == f.multi_ring_final_frame and self.ledger.pcm_frames == f.multi_ring_final_frame - f.prelude_frames);
        var wrapped: usize = 0;
        for (self.ledger.streams) |stream_value| if (stream_value.live and stream_value.consumed_wraps >= 2) {
            try require(stream_value.write_wraps >= 2 and stream_value.consumed >= 16384 and stream_value.produced >= 16384 and stream_value.admitted >= 16384 and stream_value.accepted_jobs >= 16 and stream_value.reused_jobs >= 2);
            wrapped += 1;
        };
        try require(wrapped == 2 and self.ledger.busy_closes != 0 and self.ledger.pinned_releases != 0 and self.ledger.completed_pops >= 4 and self.ledger.empty_pops != 0 and self.ledger.stream_returns >= 4 and self.ledger.stream_reuses >= 2 and self.ledger.group_returns >= 2 and self.ledger.group_reuses >= 1 and self.ledger.block_returns >= 2 and self.ledger.block_reuses >= 1 and self.ledger.job_reuses >= 4);
    }
};

const LongRecorder = struct {
    run: *f.Fixture,
    prelude: *const f.PreludeAcceptance,
    spool: *LongSpool,
    block: *LongBlock,
    buffer: []u8,
    attached: ?Attached = null,
    validation: LongValidation = .{},
    fn begin(self: *LongRecorder) !void {
        try require(self.attached == null and self.spool.count < long_max_intervals);
        try self.run.workerQuiescent();
        self.block.* = .{};
        if (self.spool.count == 0) self.block.prelude = self.prelude.*;
        const id = interval + 100 + self.spool.count;
        self.block.driving = .{ .interval_id = id };
        self.block.header = .{ .ordinal = @intCast(self.spool.count), .previous_digest = self.spool.final_digest, .frame_before = self.run.renderer.renderFrame(), .frame_after = 0, .control_tick_before = self.run.control.stream_control_tick, .control_tick_after = 0, .worker_dispatch_before = self.run.worker_request.load(.acquire), .worker_dispatch_after = 0, .ledger_before = self.validation.ledger.digest() };
        self.attached = try Attached.initInterval(self.run, null, true, true, true, id);
    }
    fn seal(self: *LongRecorder) !void {
        try self.run.workerQuiescent();
        // There is no Worker dispatch, request, engine call, consumer or
        // lifecycle caller between this closure and the next attachment.
        // Queued/completed work is deliberately not drained at this seam.
        var attached = self.attached orelse return error.InvalidEvidence;
        try attached.close(self.run, &self.block.evidence);
        self.attached = null;
        self.block.header.frame_after = self.run.renderer.renderFrame();
        self.block.header.control_tick_after = self.run.control.stream_control_tick;
        self.block.header.worker_dispatch_after = self.run.worker_request.load(.acquire);
        try self.validation.block(self.block, false);
        self.block.header.ledger_after = self.validation.ledger.digest();
        try self.spool.append(self.block, self.buffer);
    }
    fn act(self: *LongRecorder, action: LongAction) !void {
        if (self.attached == null) try self.begin();
        if (self.block.outputs.pcm_count / 2 + longFrames(action) > 1024 or self.block.outputs.tick_count + longTicks(action) > 4) {
            try self.seal();
            try self.begin();
        }
        if (self.block.driving.action_count == self.block.driving.actions.len) return error.EvidenceCapacity;
        self.block.driving.actions[self.block.driving.action_count] = action;
        self.block.driving.action_count += 1;
        try longOperate(self.run, &self.attached.?, self.block, action);
    }
};
fn longOriginal(spool: *LongSpool, block: *LongBlock, buffer: []u8) !LongValidation {
    const prelude = try a.create(f.PreludeAcceptance);
    defer a.destroy(prelude);
    prelude.* = .{};
    const run = try f.Fixture.create(.{ .prelude_acceptance = prelude });
    var finished = false;
    defer if (!finished) {
        _ = run.finish() catch unreachable;
    };
    var recorder: LongRecorder = .{ .run = run, .prelude = prelude, .spool = spool, .block = block, .buffer = buffer };
    defer if (recorder.attached) |*attached| attached.close(run, &block.evidence) catch unreachable;
    try recorder.act(.target);
    try recorder.act(.tick);
    try recorder.act(.worker_drain);
    try recorder.act(.tick);
    while (run.renderer.renderFrame() < handoff_frame) try recorder.act(.render);
    try recorder.act(.completion_pin);
    try recorder.act(.completed_busy);
    // Actual successful close/return precedes the next ordinary preparation.
    // The next owner is never reconstructed from these returned slot states.
    try recorder.act(.worker_drain);
    try recorder.act(.tick);
    try recorder.act(.source);
    try recorder.act(.tick);
    try recorder.act(.worker_drain);
    try recorder.act(.tick);
    try recorder.act(.worker_drain);
    try recorder.act(.tick);
    while (run.renderer.renderFrame() < f.multi_ring_final_frame) {
        try recorder.act(.render);
        if (run.renderer.renderFrame() % 256 == 0) {
            try recorder.act(.worker_drain);
            try recorder.act(.tick);
        }
    }
    try recorder.seal();
    try recorder.validation.finish();
    try t.expectEqual(@as(u64, 208896), recorder.validation.ledger.pcm_frames * 2 * @sizeOf(f32));
    spool.cleanup = try run.finish();
    finished = true;
    return recorder.validation;
}
fn longPreflight(spool: *const LongSpool, block: *LongBlock, buffer: []u8) !LongValidation {
    try require(spool.count != 0 and spool.count <= long_max_intervals and spool.bytes_written <= long_max_bytes - @sizeOf(LongSpool));
    var validation: LongValidation = .{};
    var offset: u64 = 0;
    for (0..spool.count) |i| {
        try require(spool.entries[i].offset == offset);
        try spool.read(i, block, buffer);
        try validation.block(block, true);
        offset += spool.entries[i].length;
    }
    try require(offset == spool.bytes_written and std.meta.eql(spool.entries[spool.count - 1].digest, spool.final_digest));
    try validation.finish();
    return validation;
}
fn longReplay(spool: *const LongSpool, expected: *LongBlock, actual: *LongBlock, buffer: []u8) !void {
    // Full sequential validation precedes fresh-owner construction. Subsequent
    // reads derive one bounded driving block, execute it, compare, then reuse
    // both work buffers. Original owners are never cloned or restored.
    _ = try longPreflight(spool, expected, buffer);
    const prelude = try a.create(f.PreludeAcceptance);
    defer a.destroy(prelude);
    prelude.* = .{};
    const run = try f.Fixture.create(.{ .read_delay_ns = 1000, .prelude_acceptance = prelude });
    var finished = false;
    defer if (!finished) {
        _ = run.finish() catch unreachable;
    };
    var validation: LongValidation = .{};
    for (0..spool.count) |i| {
        try spool.read(i, expected, buffer);
        // Re-derive measurements without consuming another live-owner ledger.
        expected.driving.measurement_count = 0;
        for (expected.evidence.reads[0..expected.evidence.read_count]) |event| if (event.payload == .query_reads) {
            const count = expected.driving.measurement_count;
            try require(count < expected.driving.measurements.len);
            expected.driving.measurements[count] = .{ .key = event.key, .measurement = event.payload.query_reads.selected_measurement };
            expected.driving.measurement_count += 1;
        };
        var tape: w.MeasurementTape = .{ .facts = expected.driving.measurements[0..expected.driving.measurement_count] };
        const driving: *const LongDriving = &expected.driving;
        actual.* = .{};
        if (i == 0) actual.prelude = prelude.*;
        actual.driving = driving.*;
        actual.header = .{ .ordinal = @intCast(i), .previous_digest = expected.header.previous_digest, .frame_before = run.renderer.renderFrame(), .frame_after = 0, .control_tick_before = run.control.stream_control_tick, .control_tick_after = 0, .worker_dispatch_before = run.worker_request.load(.acquire), .worker_dispatch_after = 0, .ledger_before = validation.ledger.digest() };
        try run.workerQuiescent();
        var attached = try Attached.initInterval(run, tape.source(), true, true, true, driving.interval_id);
        var live = true;
        defer if (live) attached.close(run, &actual.evidence) catch unreachable;
        try validateFreshBinding(expected.evidence.terminal.?.manifest, attached.readiness.manifest);
        for (driving.actions[0..driving.action_count]) |action| try longOperate(run, &attached, actual, action);
        try run.workerQuiescent();
        try tape.finish();
        try attached.close(run, &actual.evidence);
        live = false;
        actual.header.frame_after = run.renderer.renderFrame();
        actual.header.control_tick_after = run.control.stream_control_tick;
        actual.header.worker_dispatch_after = run.worker_request.load(.acquire);
        try validation.block(actual, false);
        actual.header.ledger_after = validation.ledger.digest();
        try longCompareOutputs(&expected.outputs, &actual.outputs);
        if (i == 0) try compareLongPrelude(&expected.prelude, &actual.prelude);
        try compareEvidence(&expected.evidence, &actual.evidence);
        try t.expectEqual(expected.boundary_count, actual.boundary_count);
        try t.expectEqualDeep(expected.boundaries[0..expected.boundary_count], actual.boundaries[0..actual.boundary_count]);
    }
    try validation.finish();
    try t.expect(run.reads > 0 and run.delayed_reads > 0 and !run.service.replay_mode and run.service.clock != null and run.service.throughput.frames_per_second != null);
    const cleanup = try run.finish();
    finished = true;
    try t.expectEqualDeep(spool.cleanup, cleanup);
}

test "readiness causal multi-ring segmented Opus reconstruction retains real owners and bounded spool" {
    var spool = try LongSpool.init();
    defer spool.deinit();
    const expected = try a.create(LongBlock);
    defer a.destroy(expected);
    const actual = try a.create(LongBlock);
    defer a.destroy(actual);
    const buffer = try a.alloc(u8, long_block_bytes);
    defer a.free(buffer);
    const captured = try longOriginal(&spool, expected, buffer);
    const checked = try longPreflight(&spool, expected, buffer);
    try t.expectEqualDeep(captured.ledger, checked.ledger);
    try longReplay(&spool, expected, actual, buffer);
    try longParityReplay(&spool, expected, actual, buffer, .disabled);
    try longParityReplay(&spool, expected, actual, buffer, .counter_exhaustion);
    // These are measured executions, not design estimates of event traffic.
    std.debug.print("multi-ring: intervals={d} spool={d}B ABI(read/render/accept/frontier)={d}/{d}/{d}/{d}; maxima tick(read/frontier/accept)={d}/{d}/{d} call(render)={d} interval(read/render/frontier/accept)={d}/{d}/{d}/{d}\n", .{ spool.count, spool.bytes_written + @sizeOf(LongSpool), @sizeOf(w.Event), @sizeOf(rw.Event), @sizeOf(sw.Event), @sizeOf(cw.Event), checked.ledger.max_read_tick, checked.ledger.max_frontier_tick, checked.ledger.max_acceptance_tick, checked.ledger.max_render_call, checked.ledger.max_read_interval, checked.ledger.max_render_interval, checked.ledger.max_frontier_interval, checked.ledger.max_acceptance_interval });
    std.debug.print("multi-ring actual maximum: admissions/gate={d}/{d} live-windows={d}/6\n", .{ checked.ledger.max_gate_admissions, long_gate_admissions, checked.ledger.max_live_windows });
    for (checked.ledger.streams, 0..) |stream_value, i| if (stream_value.live and stream_value.consumed_wraps >= 2) std.debug.print("multi-ring stream {d}/{d}: produced={d} consumed={d} admitted={d} physical-wraps={d}/{d} accepted-jobs={d} reused-jobs={d}\n", .{ i, stream_value.generation, stream_value.produced, stream_value.consumed, stream_value.admitted, stream_value.write_wraps, stream_value.consumed_wraps, stream_value.accepted_jobs, stream_value.reused_jobs });
}

test "readiness causal multi-ring spool rejects missing duplicate tampered seams and withheld output changes" {
    var spool = try LongSpool.init();
    defer spool.deinit();
    const block = try a.create(LongBlock);
    defer a.destroy(block);
    const buffer = try a.alloc(u8, long_block_bytes);
    defer a.free(buffer);
    _ = try longOriginal(&spool, block, buffer);
    inline for (std.meta.tags(LongSemanticMutation)) |mutation| try longSemanticNegative(&spool, block, buffer, mutation);
    var capacity_ledger: LongLedger = .{};
    for (0..6) |index| capacity_ledger.streams[index] = .{ .generation = index + 1, .live = true };
    try capacity_ledger.windowBound();
    capacity_ledger.streams[6] = .{ .generation = 7, .live = true };
    try t.expectError(error.InvalidEvidence, capacity_ledger.windowBound());
    const pending_handle: o.Handle = .{ .index = 0, .generation = 1 };
    capacity_ledger.jobs[0] = .{ .handle = pending_handle, .id = 1, .ordinal = 0, .count = 1024, .reused = false };
    try t.expectError(error.InvalidEvidence, capacity_ledger.noPending(pending_handle));
    capacity_ledger.first_gate = false;
    capacity_ledger.worker_singles_since_gate = 1;
    try t.expectError(error.InvalidEvidence, capacity_ledger.workerSingleBoundary());
    capacity_ledger.drain_needs_tick = true;
    try t.expectError(error.InvalidEvidence, capacity_ledger.gateBudgetBoundary());
    const count = spool.count;
    spool.count -= 1;
    try t.expectError(error.InvalidEvidence, longPreflight(&spool, block, buffer));
    spool.count = count;
    const second = spool.entries[1];
    spool.entries[1] = spool.entries[0];
    try t.expectError(error.InvalidEvidence, longPreflight(&spool, block, buffer));
    spool.entries[1] = second;
    const first = spool.entries[0];
    spool.entries[0] = spool.entries[1];
    spool.entries[1] = first;
    try t.expectError(error.InvalidEvidence, longPreflight(&spool, block, buffer));
    spool.entries[0] = first;
    spool.entries[1] = second;
    var byte: [1]u8 = undefined;
    try t.expectEqual(@as(usize, 1), try spool.file.readPositionalAll(t.io, &byte, first.offset + first.length - 1));
    const original_byte = byte[0];
    byte[0] ^= 0x40;
    try spool.file.writePositionalAll(t.io, &byte, first.offset + first.length - 1);
    try t.expectError(error.InvalidEvidence, longPreflight(&spool, block, buffer));
    byte[0] = original_byte;
    try spool.file.writePositionalAll(t.io, &byte, first.offset + first.length - 1);
    _ = try longPreflight(&spool, block, buffer);
    try spool.read(0, block, buffer);
    const seed_count = block.prelude.count;
    block.prelude.count = 0;
    var seed_validation: LongValidation = .{};
    try t.expectError(error.InvalidEvidence, seed_validation.block(block, true));
    block.prelude.count = seed_count;
    const seed_acceptance = for (block.prelude.events[0..block.prelude.count], 0..) |event, i| {
        if (event.acceptance != null and event.acceptance.?.publication != null) break i;
    } else return error.MissingPreludeAcceptance;
    block.prelude.events[seed_acceptance].acceptance.?.selected.?.handle.generation += 1;
    seed_validation = .{};
    try t.expectError(error.InvalidEvidence, seed_validation.block(block, true));
    try spool.read(0, block, buffer);
    const empty = for (block.evidence.reads[0..block.evidence.read_count], 0..) |event, i| {
        if (event.payload == .reconciliation and event.payload.reconciliation.kind == .completion_pop and !event.payload.reconciliation.present) break i;
    } else return error.MissingEmptyCompletion;
    const saved = block.evidence.reads[empty];
    block.evidence.reads[empty].payload.reconciliation.read_position += 1;
    var validation: LongValidation = .{};
    try t.expectError(error.InvalidEvidence, validation.block(block, true));
    block.evidence.reads[empty] = saved;
    const pin = for (block.evidence.render[0..block.evidence.render_count], 0..) |event, i| {
        if (event.payload == .resource and event.payload.resource.kind == .group_pin_return) break i;
    } else return error.MissingPinReturn;
    block.evidence.render[pin].payload.resource.mask_after ^= 1;
    validation = .{};
    try t.expectError(error.InvalidEvidence, validation.block(block, true));
    try spool.read(0, block, buffer);
    const busy = for (block.evidence.reads[0..block.evidence.read_count], 0..) |event, i| {
        if (event.payload == .stream_lifecycle and event.payload.stream_lifecycle == .close and event.payload.stream_lifecycle.close.worker_busy == true) break i;
    } else return error.MissingBusyClose;
    block.evidence.reads[busy].payload.stream_lifecycle.close.worker_busy = false;
    validation = .{};
    try t.expectError(error.InvalidEvidence, validation.block(block, true));
    try spool.read(0, block, buffer);
    const acceptance = for (block.evidence.acceptance[0..block.evidence.acceptance_count], 0..) |event, i| {
        if (event.acceptance != null and event.acceptance.?.selected != null) break i;
    } else return error.MissingAcceptance;
    block.evidence.acceptance[acceptance].acceptance.?.selected.?.handle.generation += 1;
    validation = .{};
    try t.expectError(error.InvalidEvidence, validation.block(block, true));
    try spool.read(0, block, buffer);
    validation = .{};
    try validation.block(block, true);
    try spool.read(1, block, buffer);
    block.evidence.terminal.?.manifest.initial_observation_sequence += 2;
    try t.expectError(error.InvalidEvidence, validation.block(block, true));
    try spool.read(0, block, buffer);
    block.evidence.reads[empty + 1] = block.evidence.reads[empty];
    block.evidence.reads[empty + 1].sequence += 1;
    block.evidence.reads[empty + 1].key.attempt_ordinal += 1;
    validation = .{};
    try t.expectError(error.InvalidEvidence, validation.block(block, true));
    try spool.read(0, block, buffer);
    const completion = for (block.evidence.reads[0..block.evidence.read_count], 0..) |event, i| {
        if (event.payload == .reconciliation and event.payload.reconciliation.kind == .completion_pop and event.payload.reconciliation.present) break i;
    } else return error.MissingCompletion;
    block.evidence.reads[completion].payload.reconciliation.release_cas = 0;
    validation = .{};
    try t.expectError(error.InvalidEvidence, validation.block(block, true));
    try spool.read(0, block, buffer);
    var final_pin: ?usize = null;
    for (block.evidence.render[0..block.evidence.render_count], 0..) |event, i| {
        if (event.payload == .resource and event.payload.resource.kind == .group_pin_return) final_pin = i;
    }
    const pin_index = final_pin orelse return error.MissingPinReturn;
    const pin_record = block.evidence.render[pin_index].payload.resource;
    const other_voice = for (block.evidence.render[0..pin_index]) |event| {
        if (event.payload == .resource and event.payload.resource.kind == .completion_enqueue and event.payload.resource.group_generation == pin_record.group_generation and event.payload.resource.play_index != pin_record.play_index) break event.payload.resource;
    } else return error.MissingCompletion;
    block.evidence.render[pin_index].payload.resource.instance_index = other_voice.instance_index;
    block.evidence.render[pin_index].payload.resource.instance_generation = other_voice.instance_generation;
    block.evidence.render[pin_index].payload.resource.reservation = other_voice.reservation;
    block.evidence.render[pin_index].payload.resource.start_order = other_voice.start_order;
    validation = .{};
    try t.expectError(error.InvalidEvidence, validation.block(block, true));
    try spool.read(0, block, buffer);
    const pinned = for (block.evidence.reads[0..block.evidence.read_count], 0..) |event, i| {
        if (event.payload == .reconciliation and event.payload.reconciliation.kind == .group_release and event.payload.reconciliation.pin_mask != null and event.payload.reconciliation.pin_mask.? != 0) break i;
    } else return error.MissingPinnedRelease;
    block.evidence.reads[pinned].payload.reconciliation.returned = true;
    validation = .{};
    try t.expectError(error.InvalidEvidence, validation.block(block, true));
    try spool.read(0, block, buffer);
    const held = for (block.boundaries[0..block.boundary_count], 0..) |boundary, i| {
        if (boundary.stage == .render_held) break i;
    } else return error.MissingRenderHold;
    // Move the final-pin publication before its actual Control cut. Event
    // sequence numbers and the separately stored producer streams stay intact.
    block.boundaries[held].render = block.boundaries[held + 2].render;
    validation = .{};
    try t.expectError(error.InvalidEvidence, validation.block(block, true));
    try spool.read(0, block, buffer);
    block.evidence.frontier_terminal.owner_identity += 1;
    validation = .{};
    try t.expectError(error.InvalidEvidence, validation.block(block, true));
    try spool.read(0, block, buffer);
    block.evidence.acceptance_terminal.generation += 1;
    validation = .{};
    try t.expectError(error.InvalidEvidence, validation.block(block, true));
    try spool.read(0, block, buffer);
    block.evidence.acceptance_terminal.dropped_events = 1;
    validation = .{};
    try t.expectError(error.InvalidEvidence, validation.block(block, true));
    try spool.read(0, block, buffer);
    block.evidence.frontier_terminal.failure = .queue_full;
    validation = .{};
    try t.expectError(error.InvalidEvidence, validation.block(block, true));
    try spool.read(0, block, buffer);
    block.evidence.render_terminal.suppressed_work = true;
    validation = .{};
    try t.expectError(error.InvalidEvidence, validation.block(block, true));
    try spool.read(0, block, buffer);
    block.evidence.render_terminal.final_call_sequence += 2;
    validation = .{};
    try t.expectError(error.InvalidEvidence, validation.block(block, true));
    try spool.read(0, block, buffer);
    block.header.control_tick_before = std.math.maxInt(u64);
    validation = .{};
    try t.expectError(error.InvalidEvidence, validation.block(block, true));
    try spool.read(0, block, buffer);
    validation = .{};
    try validation.block(block, true);
    const original_driver = block.driving;
    var output = block.outputs;
    output.pcm[0] ^= 1;
    try t.expectError(error.OutputMismatch, longCompareOutputs(&block.outputs, &output));
    output = block.outputs;
    output.ticks[0].source.anchor_render += 1;
    try t.expectError(error.OutputMismatch, longCompareOutputs(&block.outputs, &output));
    output = block.outputs;
    output.ticks[0].next_plan += 1;
    try t.expectError(error.OutputMismatch, longCompareOutputs(&block.outputs, &output));
    try t.expectEqual(original_driver.interval_id, block.driving.interval_id);
    try t.expectEqualSlices(LongAction, original_driver.actions[0..original_driver.action_count], block.driving.actions[0..block.driving.action_count]);
    try t.expectEqualDeep(original_driver.measurements[0..original_driver.measurement_count], block.driving.measurements[0..block.driving.measurement_count]);
}

const LongSinkProbe = struct {
    fn stream(_: *anyopaque, _: o.LifecycleRead) u64 {
        return 0;
    }
    fn scheduler(_: *anyopaque, _: rt.scheduler.ControlObservation) void {}
};
test "readiness reconciliation lifecycle refuses residual sinks and real tick clears both scopes" {
    const run = try f.Fixture.create(.{});
    defer _ = run.finish() catch unreachable;
    const evidence = try a.create(LongEvidence);
    defer a.destroy(evidence);
    evidence.* = .{};
    var attached = try Attached.initInterval(run, null, true, true, true, interval + 201);
    defer attached.close(run, evidence) catch unreachable;
    try run.pump();
    try t.expect(run.service.readiness_lifecycle_sink == null and run.control.scheduled.control_sink == null);
    try attached.drainControl(evidence);
    const token = try run.renderer.acquireDeviceQuiescence();
    defer run.renderer.releaseDeviceQuiescence(token) catch unreachable;
    run.service.readiness_lifecycle_sink = .{ .context = run, .emit = LongSinkProbe.stream };
    try t.expectError(error.InvalidState, run.control.closeReadinessWitness(attached.qs, run.renderer, token));
    try t.expectError(error.InvalidState, run.control.detachReadinessWitness(attached.qs));
    run.service.readiness_lifecycle_sink = null;
    run.control.scheduled.control_sink = .{ .context = run, .emit = LongSinkProbe.scheduler };
    try t.expectError(error.InvalidState, run.control.closeReadinessWitness(attached.qs, run.renderer, token));
    try t.expectError(error.InvalidState, run.control.detachReadinessWitness(attached.qs));
    run.control.scheduled.control_sink = null;
}

fn validateLongPrelude(prelude: *const f.PreludeAcceptance, manifest: w.Manifest, header: LongHeader, ledger: *LongLedger) !void {
    // This is the real two-tick, post-Render setup acceptance prefix. The
    // prelude audio [0,256) remains outside the strict PCM comparator. No
    // expected prelude fact is offered to the fresh owner's setup or driver.
    try require(prelude.count != 0 and prelude.count <= prelude.events.len);
    const terminal = prelude.terminal;
    try require(terminal.interval_id == 26261020 and terminal.owner_identity == manifest.stream_acceptance.owner_identity and terminal.incarnation != manifest.stream_acceptance.incarnation);
    try require(!terminal.incomplete and terminal.failure == .none and terminal.reason == .owner_boundary and terminal.dropped_events == 0 and terminal.ticks_failed == 0 and terminal.ticks_opened == 2 and terminal.ticks_closed == 2 and terminal.events_attempted == prelude.count and terminal.events_published == prelude.count);
    try require(terminal.last_control_tick == header.control_tick_before and prelude.meta.worker_dispatch == header.worker_dispatch_before);
    try require(std.meta.eql(prelude.meta.bank_hash, manifest.bank_hash) and std.meta.eql(prelude.meta.profile_hash, manifest.profile_hash) and prelude.meta.frame == f.prelude_frames and prelude.meta.frame == manifest.initial_frame and prelude.meta.gate == manifest.initial_gate and prelude.meta.call_sequence == manifest.initial_call_sequence and prelude.meta.observation_sequence == manifest.initial_observation_sequence);
    var carry_handles: [2]o.Handle = undefined;
    var carry_count: usize = 0;
    var tick_open = false;
    var ticks: u32 = 0;
    for (prelude.events[0..prelude.count], 0..) |event, i| {
        try require(event.sequence == i + 1 and event.incarnation == terminal.incarnation and event.generation == terminal.generation and event.interval_id == terminal.interval_id and event.owner_identity == terminal.owner_identity);
        if (event.kind == .tick_open) {
            try require(!tick_open);
            tick_open = true;
            ticks += 1;
        }
        try require(tick_open);
        if (event.kind == .tick_close) {
            try require(event.outcome == .success and event.error_code == 0);
            tick_open = false;
        }
        if (event.visibility) |visibility| try require(visibility.descriptor == null and !visibility.acknowledged and visibility.tail == visibility.read);
        if (event.acceptance) |acceptance| if (acceptance.selected) |selected| {
            const publication = acceptance.publication orelse return error.InvalidEvidence;
            try require(carry_count < carry_handles.len and acceptance.outcome == .accepted and !acceptance.replay_mode and acceptance.runtime_attached and acceptance.position.accepted_control_frame == f.prelude_frames);
            const available = acceptance.availability.available orelse return error.InvalidEvidence;
            const consumed = acceptance.availability.consumed orelse return error.InvalidEvidence;
            const produced = acceptance.availability.produced orelse return error.InvalidEvidence;
            // Setup renders [0,256), but the authored initial source starts at
            // its real scheduled frame. Only the actual acquired ring prefix
            // determines how much high-water capacity this top-up restores.
            try require(acceptance.availability.frame == prelude.meta.frame and acceptance.availability.sequence_before == prelude.meta.observation_sequence and acceptance.availability.sequence_after == prelude.meta.observation_sequence);
            try require(produced == f.streaming.release_profile.high_frames and consumed > 0 and consumed <= f.prelude_frames and produced >= consumed and available == produced - consumed and available < f.streaming.release_profile.high_frames);
            const refill = f.streaming.release_profile.high_frames - available;
            try require(refill <= f.streaming.release_profile.decode_chunk_frames and selected.ordinal == produced and selected.count == refill and publication.prefix_start == selected.ordinal and publication.prefix_end == try longAdd(selected.ordinal, selected.count));
            try require(publication.asset_generation == manifest.asset_generation and publication.transport_epoch == manifest.transport_epoch and std.meta.eql(publication.profile_hash, manifest.profile_hash));
            for (carry_handles[0..carry_count]) |handle| try require(!sameHandle(handle, selected.handle));
            carry_handles[carry_count] = selected.handle;
            carry_count += 1;
            const stream_value = try ledger.stream(selected.handle);
            stream_value.produced = selected.ordinal;
            stream_value.admitted = selected.ordinal;
            try require(selected.slot < ledger.jobs.len and ledger.jobs[selected.slot] == null);
            try ledger.noPending(selected.handle);
            ledger.jobs[selected.slot] = .{ .handle = selected.handle, .id = selected.descriptor.job, .ordinal = selected.ordinal, .count = selected.count, .reused = false };
            ledger.last_job = @max(ledger.last_job, selected.descriptor.job);
        };
        try ledger.accept(event, false);
    }
    try require(!tick_open and ticks == 2 and carry_count == 2);
    for (ledger.jobs) |job| try require(job == null);
}
fn compareLongPrelude(expected: *const f.PreludeAcceptance, actual: *const f.PreludeAcceptance) !void {
    if (expected.count > expected.events.len or actual.count > actual.events.len or expected.count != actual.count or !std.meta.eql(expected.meta, actual.meta)) return error.OutputMismatch;
    var terminal = expected.terminal;
    terminal.owner_identity = actual.terminal.owner_identity;
    terminal.incarnation = actual.terminal.incarnation;
    terminal.generation = actual.terminal.generation;
    if (!std.meta.eql(terminal, actual.terminal)) return error.OutputMismatch;
    for (expected.events[0..expected.count], actual.events[0..actual.count]) |old, fresh| {
        var normalized = old;
        normalized.owner_identity = fresh.owner_identity;
        normalized.incarnation = fresh.incarnation;
        normalized.generation = fresh.generation;
        if (!std.meta.eql(normalized, fresh)) return error.OutputMismatch;
    }
}

const LongSemanticMutation = enum { return_plan_generation, reuse_old_block_generation, reap_live_reference, omit_visibility_ack, retain_reference, bind_command, return_command, skipped_fold_attempt, skipped_fold_after, late_retain, acceptance_worker_job, excessive_drain, unconsumed_frontier };
fn longSemanticNegative(spool: *const LongSpool, block: *LongBlock, buffer: []u8, mutation: LongSemanticMutation) !void {
    var validation: LongValidation = .{};
    var changed = false;
    var first_block_generation: [64]u64 = @splat(0);
    for (0..spool.count) |i| {
        try spool.read(i, block, buffer);
        if (!changed) switch (mutation) {
            .unconsumed_frontier => {
                for (block.evidence.render[0..block.evidence.render_count]) |*event| {
                    if (event.payload == .stream_attempt and event.payload.stream_attempt.result == .empty and event.payload.stream_attempt.read != 0) {
                        event.payload.stream_attempt.read -= 1;
                        changed = true;
                        break;
                    }
                }
            },
            .excessive_drain => {
                for (block.driving.actions[0..block.driving.action_count]) |*action| if (action.* == .source) {
                    // Both actions have an empty observation boundary. This
                    // adds a fourth drain to the real cross-seam catch-up span
                    // without changing event/attempt sequence or tick counts.
                    action.* = .worker_drain;
                    changed = true;
                    break;
                };
            },
            .acceptance_worker_job => {
                for (block.evidence.acceptance[0..block.evidence.acceptance_count]) |*event| {
                    if (event.acceptance) |*accepted| if (accepted.actual_worker != null and accepted.accepted != null) {
                        // Keep both copied Worker payloads mutually identical,
                        // but splice them away from the selected/fold lifetime.
                        accepted.actual_worker.?.job +%= 1;
                        accepted.accepted.?.input.payload.worker.job = accepted.actual_worker.?.job;
                        changed = true;
                        break;
                    };
                }
            },
            .late_retain => {
                var retained_index: ?usize = null;
                for (block.evidence.reads[0..block.evidence.read_count], 0..) |event, index| {
                    if (retained_index == null and event.payload == .reconciliation and event.payload.reconciliation.kind == .schedule_group_retain) retained_index = index;
                    if (retained_index != null and event.payload == .scheduler_control and event.payload.scheduler_control == .prepare_horizon) {
                        const begin = retained_index.?;
                        const retained = block.evidence.reads[begin];
                        const final_sequence = block.evidence.reads[index].sequence;
                        const final_attempt = block.evidence.reads[index].key.attempt_ordinal;
                        // Preserve the valid per-producer event/attempt stream
                        // while moving the ownership operation across the
                        // scheduler's actual preparation-entry boundary.
                        for (begin..index) |position| {
                            const sequence = block.evidence.reads[position].sequence;
                            const attempt = block.evidence.reads[position].key.attempt_ordinal;
                            block.evidence.reads[position] = block.evidence.reads[position + 1];
                            block.evidence.reads[position].sequence = sequence;
                            block.evidence.reads[position].key.attempt_ordinal = attempt;
                        }
                        block.evidence.reads[index] = retained;
                        block.evidence.reads[index].sequence = final_sequence;
                        block.evidence.reads[index].key.attempt_ordinal = final_attempt;
                        changed = true;
                        break;
                    }
                }
            },
            .skipped_fold_attempt, .skipped_fold_after => {
                for (block.evidence.reads[0..block.evidence.read_count]) |*event| {
                    if (event.payload == .throughput and !event.payload.throughput.attempted) {
                        if (mutation == .skipped_fold_attempt) event.payload.throughput.attempted = true else event.payload.throughput.after.version +%= 1;
                        changed = true;
                        break;
                    }
                }
            },
            .retain_reference, .bind_command, .return_command => {
                const kind: w.ReconciliationKind = switch (mutation) {
                    .retain_reference => .schedule_group_retain,
                    .bind_command => .schedule_group_bind,
                    .return_command => .schedule_group_return,
                    else => unreachable,
                };
                for (block.evidence.reads[0..block.evidence.read_count]) |*event| {
                    if (event.payload == .reconciliation and event.payload.reconciliation.kind == kind) {
                        const record = &event.payload.reconciliation;
                        if (mutation == .retain_reference) {
                            record.references = (record.references orelse return error.InvalidEvidence) +% 1;
                        } else record.command_id +%= 1;
                        changed = true;
                        break;
                    }
                }
            },
            .return_plan_generation => {
                for (block.evidence.reads[0..block.evidence.read_count]) |*event| {
                    if (event.payload == .scheduler_control and event.payload.scheduler_control == .slot_return) {
                        event.payload.scheduler_control.slot_return.plan.generation +%= 1;
                        changed = true;
                        break;
                    }
                }
            },
            .reuse_old_block_generation => {
                for (block.evidence.reads[0..block.evidence.read_count]) |*event| {
                    if (event.payload == .scheduler_control and event.payload.scheduler_control == .prepared) {
                        const prepared = &event.payload.scheduler_control.prepared;
                        const index = prepared.block.index;
                        try require(index < first_block_generation.len);
                        if (first_block_generation[index] == 0) {
                            first_block_generation[index] = prepared.block.generation;
                        } else {
                            prepared.block.generation = first_block_generation[index];
                            changed = true;
                            break;
                        }
                    }
                }
            },
            .reap_live_reference => {
                for (block.evidence.reads[0..block.evidence.read_count]) |*event| {
                    if (event.payload == .scheduler_control and event.payload.scheduler_control == .plan_reap and event.payload.scheduler_control.plan_reap.returned) {
                        event.payload.scheduler_control.plan_reap.block_refs = 1;
                        changed = true;
                        break;
                    }
                }
            },
            .omit_visibility_ack => {
                for (block.evidence.acceptance[0..block.evidence.acceptance_count]) |*event| {
                    if (event.visibility) |visibility| if (visibility.acknowledged and visibility.descriptor != null) {
                        // Keep the poll and its event sequence, but suppress
                        // only the claimed return. The later actual close may
                        // not borrow an unobserved acknowledgment from future
                        // PCM or the expected-output comparator.
                        event.visibility = .{ .tail = visibility.tail, .read = visibility.tail };
                        changed = true;
                        break;
                    };
                }
            },
        };
        // Deliberately skip only the stored ledger digest. This tests the
        // semantic predicate even if an attacker repacks checksums/digests.
        validation.block(block, false) catch |err| {
            try t.expect(changed);
            try t.expect(err == error.InvalidEvidence);
            return;
        };
    }
    return error.SemanticMutationWasAccepted;
}

test "readiness causal scalar codec preserves full nonexhaustive identities and rejects invalid closed tags" {
    const WideIdentity = enum(u64) { invalid = 0, _ };
    const NarrowIdentity = enum(u5) { invalid = 0, _ };
    const ClosedTag = enum(u8) { first = 1, second = 2 };
    const wide: WideIdentity = @enumFromInt(@as(u64, 0x0123456789abcdef));
    var bytes: [16]u8 = undefined;
    var encoder: LongEncoder = .{ .bytes = &bytes };
    try encoder.put(wide);
    try t.expectEqual(@as(usize, 8), encoder.offset);
    try t.expectEqualSlices(u8, &.{ 0xef, 0xcd, 0xab, 0x89, 0x67, 0x45, 0x23, 0x01 }, bytes[0..encoder.offset]);
    var decoder: LongDecoder = .{ .bytes = bytes[0..encoder.offset] };
    try t.expectEqual(wide, try decoder.get(WideIdentity));
    for (0..encoder.offset) |length| {
        decoder = .{ .bytes = bytes[0..length] };
        try t.expectError(error.InvalidEvidence, decoder.get(WideIdentity));
    }
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    longHash(&hash, wide);
    var actual_hash: [32]u8 = undefined;
    var encoded_hash: [32]u8 = undefined;
    hash.final(&actual_hash);
    std.crypto.hash.sha2.Sha256.hash(bytes[0..encoder.offset], &encoded_hash, .{});
    try t.expectEqualSlices(u8, &encoded_hash, &actual_hash);
    encoder = .{ .bytes = &bytes };
    try encoder.put(@as(NarrowIdentity, @enumFromInt(31)));
    decoder = .{ .bytes = bytes[0..encoder.offset] };
    try t.expectEqual(@as(NarrowIdentity, @enumFromInt(31)), try decoder.get(NarrowIdentity));
    bytes[0] = 32;
    decoder = .{ .bytes = bytes[0..encoder.offset] };
    try t.expectError(error.InvalidEvidence, decoder.get(NarrowIdentity));
    encoder = .{ .bytes = &bytes };
    try encoder.put(ClosedTag.second);
    try t.expectEqual(@as(usize, 4), encoder.offset);
    decoder = .{ .bytes = bytes[0..encoder.offset] };
    try t.expectEqual(ClosedTag.second, try decoder.get(ClosedTag));
    bytes[0] = 3;
    decoder = .{ .bytes = bytes[0..encoder.offset] };
    try t.expectError(error.InvalidEvidence, decoder.get(ClosedTag));
}

const LongParity = enum { disabled, counter_exhaustion };
fn longNoObservers(run: *const f.Fixture) !void {
    try t.expect(run.control.readiness_binding == null and run.control.control_frontier_binding == null and run.control.stream_acceptance_binding == null and run.renderer.render_causal_binding == null);
    try t.expect(run.service.readiness_supply_sink == null and run.service.readiness_lifecycle_sink == null and run.control.scheduled.control_sink == null);
}
fn longParityReplay(spool: *const LongSpool, expected: *LongBlock, actual: *LongBlock, buffer: []u8, mode: LongParity) !void {
    _ = try longPreflight(spool, expected, buffer);
    // No prelude observer and no replacement clock. The fully disabled run
    // uses its genuine independent local measurements under the same external
    // actions; passing proves output parity for these actual conditions, not
    // identity of host timing or universal independence from throughput.
    const run = try f.Fixture.create(.{});
    var finished = false;
    defer if (!finished) {
        _ = run.finish() catch unreachable;
    };
    for (0..spool.count) |i| {
        try spool.read(i, expected, buffer);
        actual.* = .{};
        actual.driving = .{ .interval_id = expected.driving.interval_id, .action_count = expected.driving.action_count };
        @memcpy(actual.driving.actions[0..actual.driving.action_count], expected.driving.actions[0..expected.driving.action_count]);
        var tape: w.MeasurementTape = undefined;
        var attached: ?Attached = null;
        if (mode == .counter_exhaustion) {
            // Only this controlled loss comparison receives the already
            // explicit query-measurement input contract. Local Worker elapsed
            // times and throughput folding still run normally.
            expected.driving.measurement_count = 0;
            for (expected.evidence.reads[0..expected.evidence.read_count]) |event| if (event.payload == .query_reads) {
                const count = expected.driving.measurement_count;
                try require(count < expected.driving.measurements.len);
                expected.driving.measurements[count] = .{ .key = event.key, .measurement = event.payload.query_reads.selected_measurement };
                expected.driving.measurement_count += 1;
            };
            tape = .{ .facts = expected.driving.measurements[0..expected.driving.measurement_count] };
            attached = try Attached.initInterval(run, tape.source(), true, true, true, expected.driving.interval_id);
            if (i == 0) {
                // Solely the opt-in observer's checked operation identity,
                // never an engine playback/resource/job state setter.
                run.control.scheduled.control_operation_sequence = std.math.maxInt(u64);
            }
        } else try longNoObservers(run);
        var live = attached != null;
        defer if (live) attached.?.close(run, &actual.evidence) catch unreachable;
        for (actual.driving.actions[0..actual.driving.action_count]) |action| {
            try longOperate(run, if (attached) |*value| value else null, actual, action);
            if (mode == .disabled) try longNoObservers(run);
        }
        try run.workerQuiescent();
        if (attached) |*observer| {
            try tape.finish();
            try observer.close(run, &actual.evidence);
            live = false;
            try t.expect(actual.evidence.terminal.?.incomplete and actual.evidence.terminal.?.failure == .counter_exhausted);
            try t.expect(actual.evidence.terminal.?.dropped_events > 0);
        }
        try longNoObservers(run);
        try longCompareOutputs(&expected.outputs, &actual.outputs);
    }
    try t.expect(run.service.clock != null and run.service.throughput.frames_per_second != null and !run.service.replay_mode and run.worker_jobs != 0);
    const cleanup = try run.finish();
    finished = true;
    try t.expectEqualDeep(spool.cleanup, cleanup);
    std.debug.print("multi-ring parity: {s} complete through frame {d}, exact PCM/source/plan/cleanup\n", .{ @tagName(mode), f.multi_ring_final_frame });
}

// RCF3 is deliberately test-private. Its pages are transport units only: all
// four producer identities, every grammar and the real LongLedger survive them.
const continuous_interval: u64 = interval + 10_000;
const continuous_event_limit: u64 = 65_536;
const continuous_action_limit: u64 = 4096;
const continuous_record_limit: u64 = continuous_event_limit * 4 + continuous_action_limit * 5;
const ContinuousBounds = struct {
    records: u64 = continuous_record_limit,
    actions: u64 = continuous_action_limit,
    file_bytes: u64 = long_max_bytes,
    frame_end: u64 = f.multi_ring_final_frame,
    pending_acceptance: u32 = sw.slot_capacity,
    query_facts: u32 = w.queries_per_tick,
};
const ContinuousManifest = struct {
    bounds: ContinuousBounds = .{},
    descriptor: capture_control.Descriptor,
    readiness: w.Manifest,
    render: rw.Manifest,
    incarnation: u64,
    generation: u64,
    control_tick: u64,
    control_serial: u64,
    worker_dispatch: u64,
};
const ContinuousTerminals = struct {
    terminal: ?w.Terminal,
    frontier_terminal: cw.Terminal,
    acceptance_terminal: sw.Terminal,
    render_terminal: rw.Terminal,
};
const ContinuousAction = struct { ordinal: u64, kind: LongAction };
const ContinuousCut = struct { stage: enum { render_held, worker_completed, control_done }, job: ?u64 = null };
const ContinuousPrelude = struct { meta: f.PreludeMeta, terminal: sw.Terminal, count: u8 };
const ContinuousRecord = union(enum) {
    manifest: ContinuousManifest,
    prelude: ContinuousPrelude,
    prelude_acceptance: sw.Event,
    prelude_end: void,
    action: ContinuousAction,
    frontier: cw.Event,
    acceptance: sw.Event,
    readiness: w.Event,
    render: rw.Event,
    cut: ContinuousCut,
    tick_output: LongTickOutput,
    pcm_output: [f.quantum * 2]u32,
    action_end: u64,
    terminals: ContinuousTerminals,
    cleanup: f.Cleanup,
    end: void,
};
fn canonicalMaximum(comptime T: type) usize {
    return switch (@typeInfo(T)) {
        .int => |info| (info.bits + 7) / 8,
        .bool => 1,
        .@"enum" => |info| if (info.is_exhaustive) 4 else canonicalMaximum(info.tag_type),
        .array => |info| info.len * canonicalMaximum(info.child),
        .optional => |info| 1 + canonicalMaximum(info.child),
        .@"struct" => |info| blk: {
            var size: usize = 0;
            inline for (info.fields) |field| size += canonicalMaximum(field.type);
            break :blk size;
        },
        .@"union" => |info| blk: {
            var size: usize = 0;
            inline for (info.fields) |field| size = @max(size, canonicalMaximum(field.type));
            break :blk canonicalMaximum(info.tag_type.?) + size;
        },
        .void => 0,
        else => @compileError("noncanonical continuous record"),
    };
}
fn canonicalLength(value: anytype) usize {
    const T = @TypeOf(value);
    return switch (@typeInfo(T)) {
        .int, .bool, .@"enum", .void => canonicalMaximum(T),
        .array => blk: {
            var size: usize = 0;
            for (value) |item| size += canonicalLength(item);
            break :blk size;
        },
        .optional => if (value) |inner| 1 + canonicalLength(inner) else 1,
        .@"struct" => |info| blk: {
            var size: usize = 0;
            inline for (info.fields) |field| size += canonicalLength(@field(value, field.name));
            break :blk size;
        },
        .@"union" => |info| blk: {
            const tag = std.meta.activeTag(value);
            inline for (info.fields) |field| if (std.mem.eql(u8, @tagName(tag), field.name)) break :blk canonicalLength(tag) + canonicalLength(@field(value, field.name));
            unreachable;
        },
        else => @compileError("noncanonical continuous record"),
    };
}
const continuous_record_max = blk: {
    @setEvalBranchQuota(100_000);
    break :blk canonicalMaximum(ContinuousRecord);
};
comptime {
    if (continuous_record_max + 4 > 64 * 1024) @compileError("full canonical acceptance record must fit one page");
}

/// One reusable, bounded causal state, not a per-page LongBlock. Acceptance
/// records wait only for the readiness fold/anchor that precedes their actual
/// publication; they cannot become visible to an earlier action or Render gate.
const ContinuousValidation = struct {
    ledger: LongLedger = .{},
    manifest: ?ContinuousManifest = null,
    prelude: f.PreludeAcceptance = .{},
    prelude_expected: usize = 0,
    prelude_started: bool = false,
    prelude_done: bool = false,
    acceptance_pending: [sw.slot_capacity]sw.Event = undefined,
    acceptance_read: u64 = 0,
    sequences: [4]u64 = @splat(0), // frontier, acceptance, readiness, Render
    pending_high_water: usize = 0,
    records: u64 = 0,
    semantic_hashes: [4]std.crypto.hash.sha2.Sha256 = @splat(.init(.{})),
    action: ?ContinuousAction = null,
    actions: u64 = 0,
    action_calls: u64 = 0,
    action_ticks: u64 = 0,
    action_pcm: u8 = 0,
    action_output: u8 = 0,
    cut_stage: u8 = 0,
    held_group: ?rt.scheduler.Handle = null,
    held_mask: u16 = 0,
    held_job: ?u64 = null,
    last_resource: ?rw.ResourceEvent = null,
    call_open: bool = false,
    call_sequence: u64 = 0,
    call_events: u32 = 0,
    gate_open: bool = false,
    gate_finished: bool = false,
    gate_empty: bool = false,
    gate_frontier: ?u64 = null,
    gate_admissions: u32 = 0,
    tick_open: bool = false,
    tick: u64 = 0,
    tick_events: u32 = 0,
    tick_queries: u32 = 0,
    query_output: ?o.QueryKey = null,
    completion_closed: bool = false,
    attempt: u64 = 0,
    peer_open: [2]bool = @splat(false),
    peer_tick: [2]u64 = @splat(0),
    peer_events: [2]u32 = @splat(0),
    peer_ordinals: [2]u64 = @splat(0),
    peer_anchors: [2][64]struct { sequence: u64, tick: u64, control_tick: u64, ordinal: u64, kind: u8, phase: cw.Phase } = undefined,
    last_anchors: w.Anchors = .{},
    readiness_phase: u8 = 0,
    terminals: ?ContinuousTerminals = null,
    cleanup: ?f.Cleanup = null,
    ended: bool = false,
    fn feed(self: *ContinuousValidation, record: ContinuousRecord) !void {
        try require(!self.ended and self.records < continuous_record_limit);
        self.records += 1;
        if (record == .manifest) {
            try require(self.manifest == null and self.records == 1);
            const manifest = record.manifest;
            const m = manifest.readiness;
            const r = manifest.render;
            try require(std.meta.eql(manifest.bounds, ContinuousBounds{}));
            try require(manifest.descriptor.version == 1 and manifest.descriptor.incarnation != 0 and manifest.descriptor.interval_id == continuous_interval and manifest.descriptor.event_limit == continuous_event_limit);
            try require(m.interval_id == manifest.descriptor.interval_id and manifest.incarnation != 0 and manifest.generation != 0 and m.capture_reconciliation and m.capture_acquisitions and r.capture_reconciliation and r.capture_terminal_invalidations);
            try require(m.initial_frame == f.prelude_frames);
            _ = try longAdd(m.initial_gate, continuous_action_limit);
            _ = try longAdd(m.initial_call_sequence, continuous_action_limit * 2);
            _ = try longAdd(m.initial_observation_sequence, continuous_action_limit * 2);
            _ = try longAdd(manifest.control_tick, continuous_action_limit);
            _ = try longAdd(manifest.control_serial, continuous_action_limit);
            inline for (.{ "interval_id", "renderer_identity", "music_handle_incarnation", "music_context", "transport_epoch", "asset_generation", "initial_frame", "initial_gate", "initial_call_sequence" }) |field| try require(std.meta.eql(@field(m, field), @field(r, field)));
            try require(std.meta.eql(m.control_frontier, r.control_frontier) and std.meta.eql(m.stream_acceptance, r.stream_acceptance));
            self.manifest = manifest;
            self.call_sequence = m.initial_call_sequence;
            return;
        }
        const m = (self.manifest orelse return error.InvalidEvidence).readiness;
        if (!self.prelude_done) {
            switch (record) {
                .prelude => |prelude| {
                    try require(!self.prelude_started and prelude.count > 0 and prelude.count <= self.prelude.events.len);
                    self.prelude_started = true;
                    self.prelude_expected = prelude.count;
                    self.prelude.meta = prelude.meta;
                    self.prelude.terminal = prelude.terminal;
                },
                .prelude_acceptance => |event| {
                    try require(self.prelude_started and self.prelude.count < self.prelude_expected);
                    self.prelude.events[self.prelude.count] = event;
                    self.prelude.count += 1;
                },
                .prelude_end => {
                    try require(self.prelude_started and self.prelude.count == self.prelude_expected);
                    const initial = self.manifest.?;
                    try validateLongPrelude(&self.prelude, m, .{ .ordinal = 0, .previous_digest = @splat(0), .frame_before = m.initial_frame, .frame_after = m.initial_frame, .control_tick_before = initial.control_tick, .control_tick_after = initial.control_tick, .worker_dispatch_before = initial.worker_dispatch, .worker_dispatch_after = initial.worker_dispatch }, &self.ledger);
                    self.prelude_done = true;
                },
                else => return error.InvalidEvidence,
            }
            return;
        }
        switch (record) {
            .action => |action| {
                try require(self.terminals == null and self.action == null and self.actions < continuous_action_limit and action.ordinal == self.actions + 1);
                self.action = action;
                self.action_calls = self.ledger.calls;
                self.action_ticks = self.ledger.ticks;
                self.action_pcm = 0;
                self.action_output = 0;
            },
            .frontier => |event| {
                try self.peerEvent(event, 0);
            },
            .acceptance => |event| {
                const index = try self.acceptanceIndex(event.sequence);
                try self.peerEvent(event, 1);
                const pending = self.sequences[1] - self.acceptance_read;
                self.acceptance_pending[index] = event;
                self.pending_high_water = @max(self.pending_high_water, @as(usize, @intCast(pending)));
            },
            .readiness => |event| try self.readiness(event),
            .render => |event| try self.render(event),
            .cut => |cut| try self.feedCut(cut),
            .tick_output => {
                try require(self.action != null and !self.tick_open and self.action_output == 0 and self.ledger.ticks == self.action_ticks + 1);
                try self.acceptThrough(self.sequences[1]);
                self.action_output = 1;
            },
            .pcm_output => {
                try require(self.action != null and !self.call_open and self.action_pcm == 0 and self.ledger.calls == self.action_calls + 1);
                self.action_pcm = 1;
            },
            .action_end => |ordinal| {
                const action = self.action orelse return error.InvalidEvidence;
                try require(ordinal == action.ordinal and !self.call_open and !self.tick_open and self.query_output == null and self.acceptance_read == self.sequences[1]);
                try require(self.ledger.calls - self.action_calls == longFrames(action.kind) / f.quantum and self.ledger.ticks - self.action_ticks == longTicks(action.kind));
                try require(self.action_pcm == longFrames(action.kind) / f.quantum and self.action_output == longTicks(action.kind));
                try require(!self.peer_open[0] and !self.peer_open[1] and self.ledger.pending_fold == null and self.ledger.operation_depth == 0 and self.ledger.preparation == null);
                if (action.kind == .completion_pin or action.kind == .completed_busy) try require(self.cut_stage == 2) else try require(self.cut_stage == 0);
                if (action.kind == .completion_pin) {
                    const group = try self.ledger.groupFor(self.held_group orelse return error.InvalidEvidence);
                    try require(group.mask == 0 and group.returned == group.completed);
                    self.held_group = null;
                }
                if (action.kind == .worker_drain) try self.ledger.workerDrainBoundary();
                self.ledger.worker_busy_constraint = false;
                self.held_job = null;
                self.cut_stage = 0;
                self.actions = ordinal;
                self.action = null;
            },
            .terminals => |terminals| {
                try require(self.action == null and self.terminals == null);
                try self.finalTerminals(terminals);
                self.terminals = terminals;
            },
            .cleanup => |cleanup| {
                try require(self.terminals != null and self.cleanup == null and cleanup.leases == 0 and cleanup.instances == 0 and cleanup.opens > 0 and cleanup.opens == cleanup.closes);
                self.cleanup = cleanup;
            },
            .end => {
                try self.finish();
                self.ended = true;
            },
            else => return error.InvalidEvidence,
        }
    }
    fn semanticDigests(self: *const ContinuousValidation) [4][32]u8 {
        var result: [4][32]u8 = undefined;
        for (self.semantic_hashes, &result) |hash, *digest| {
            var copy = hash;
            copy.final(digest);
        }
        return result;
    }
    fn acceptanceIndex(self: *const ContinuousValidation, sequence: u64) !usize {
        try require(sequence == try longAdd(self.sequences[1], 1));
        const pending = std.math.sub(u64, sequence, self.acceptance_read) catch return error.InvalidEvidence;
        try require(pending > 0 and pending <= self.acceptance_pending.len);
        return @intCast((sequence - 1) % self.acceptance_pending.len);
    }
    fn acceptThrough(self: *ContinuousValidation, sequence: u64) !void {
        try require(sequence >= self.acceptance_read and sequence <= self.sequences[1]);
        while (self.acceptance_read < sequence) {
            const event = self.acceptance_pending[@intCast(self.acceptance_read % self.acceptance_pending.len)];
            try require(event.sequence == self.acceptance_read + 1);
            try self.ledger.accept(event, true);
            self.acceptance_read += 1;
        }
    }
    fn peerEvent(self: *ContinuousValidation, event: anytype, comptime index: usize) !void {
        try require(self.action != null and self.terminals == null);
        const m = self.manifest.?.readiness;
        try require(event.sequence == try longAdd(self.sequences[index], 1) and event.sequence <= continuous_event_limit and peerEqual(event, if (index == 0) m.control_frontier else m.stream_acceptance));
        if (event.kind == .tick_open) {
            try require(!self.peer_open[index] and event.tick_serial == try longAdd(self.manifest.?.control_serial, self.ledger.ticks + 1));
            self.peer_ordinals[index] = 0;
            self.peer_open[index] = true;
            self.peer_tick[index] = event.tick_serial;
            self.peer_events[index] = 0;
        }
        try require(self.peer_open[index] and event.tick_serial == self.peer_tick[index] and event.control_tick == try longAdd(self.manifest.?.control_tick, self.ledger.ticks + 1));
        if (index == 0) {
            if (event.kind == .plan_query) {
                try require(event.query_ordinal == try longAdd(self.peer_ordinals[index], 1));
                self.peer_ordinals[index] = event.query_ordinal;
            }
        } else if (event.kind == .visibility_poll or event.kind == .acceptance) {
            try require(event.attempt_ordinal == try longAdd(self.peer_ordinals[index], 1));
            self.peer_ordinals[index] = event.attempt_ordinal;
        }
        self.peer_anchors[index][@intCast((event.sequence - 1) % 64)] = .{ .sequence = event.sequence, .tick = event.tick_serial, .control_tick = event.control_tick, .ordinal = self.peer_ordinals[index], .kind = @intCast(@intFromEnum(event.kind)), .phase = event.phase };
        self.peer_events[index] += 1;
        try require(self.peer_events[index] <= 64);
        if (event.kind == .tick_close) {
            try require(event.outcome == .success and event.error_code == 0);
            self.peer_open[index] = false;
            if (index == 0) self.ledger.max_frontier_tick = @max(self.ledger.max_frontier_tick, self.peer_events[index]) else self.ledger.max_acceptance_tick = @max(self.ledger.max_acceptance_tick, self.peer_events[index]);
        }
        self.sequences[index] = event.sequence;
        var normalized = event;
        normalized.incarnation = 0;
        normalized.generation = 0;
        normalized.owner_identity = 0;
        longHash(&self.semantic_hashes[index], normalized);
    }
    fn render(self: *ContinuousValidation, event: rw.Event) !void {
        try require(self.action != null and self.terminals == null);
        const m = self.manifest.?.readiness;
        try require(event.sequence == try longAdd(self.sequences[3], 1) and event.sequence <= continuous_event_limit and event.incarnation == m.render_incarnation and event.generation == m.render_generation);
        self.sequences[3] = event.sequence;
        var normalized = event;
        normalized.incarnation = 0;
        normalized.generation = 0;
        longHash(&self.semantic_hashes[3], normalized);
        if (event.payload == .call_begin) {
            try require(!self.call_open and event.payload.call_begin.valid and event.payload.call_begin.requested_frames == f.quantum and event.payload.call_begin.channels == 2);
            self.call_open = true;
            self.call_sequence = try longAdd(self.call_sequence, 1);
            self.call_events = 0;
            self.gate_open = false;
            self.gate_finished = false;
        }
        try require(self.call_open and event.render_call_sequence == self.call_sequence);
        self.call_events += 1;
        try require(self.call_events <= rw.events_per_call);
        switch (event.payload) {
            .gate_begin => {
                try require(!self.gate_open and !self.gate_finished);
                self.gate_open = true;
                self.gate_empty = false;
                self.gate_frontier = null;
                self.gate_admissions = 0;
            },
            .frontier => |frontier| {
                try require(self.gate_open and self.gate_frontier == null and !self.gate_empty and self.ledger.publication_ordinal == frontier.value);
                self.gate_frontier = frontier.value;
            },
            .stream_attempt => |attempt| {
                try require(self.gate_open and !self.gate_empty and self.gate_frontier != null and attempt.frontier == self.gate_frontier.? and attempt.error_code == 0);
                if (self.ledger.publication_read) |read| try require(attempt.read == read);
                if (attempt.descriptor) |descriptor| {
                    try require(attempt.result == .admitted and descriptor.publication_ordinal == try longAdd(attempt.read, 1));
                    const index: usize = @intCast(descriptor.publication_ordinal % self.ledger.publications.len);
                    var publication = self.ledger.publications[index] orelse return error.InvalidEvidence;
                    try require(std.meta.eql(publication.descriptor, descriptor) and !publication.admitted and attempt.effects.read_advanced and attempt.effects.visible_advanced);
                    publication.admitted = true;
                    self.ledger.publications[index] = publication;
                    self.ledger.publication_read = descriptor.publication_ordinal;
                    const stream = try self.ledger.stream(.{ .index = descriptor.stream_slot, .generation = descriptor.stream_generation });
                    try require(descriptor.prefix_start == stream.admitted);
                    stream.admitted = descriptor.prefix_end;
                    self.gate_admissions += 1;
                    try require(self.gate_admissions <= long_gate_admissions);
                    self.ledger.max_gate_admissions = @max(self.ledger.max_gate_admissions, self.gate_admissions);
                } else {
                    try require(attempt.result == .empty and attempt.read == attempt.frontier and attempt.head == null and !attempt.effects.read_advanced and !attempt.effects.visible_advanced);
                    self.gate_empty = true;
                    self.ledger.publication_read = attempt.read;
                }
            },
            .gate_end => {
                try require(self.gate_open and self.gate_empty and self.gate_frontier != null and self.ledger.publication_read == self.ledger.publication_ordinal);
                for (self.ledger.publications) |publication| if (publication) |pending| try require(pending.admitted);
                try self.ledger.gateBudgetBoundary();
                self.gate_open = false;
                self.gate_finished = true;
            },
            .resource => |resource| {
                try require(resource.context == m.music_context and resource.bank_generation == m.asset_generation and resource.group_generation != 0);
                try require(resource.substage == (if (self.gate_open) rw.CallSubstage.in_gate else if (self.gate_finished) rw.CallSubstage.after_gate else rw.CallSubstage.before_gate));
                try self.ledger.resource(resource);
                self.last_resource = resource;
            },
            .call_end => |closed| {
                try require(!self.gate_open and self.gate_finished and closed.completed and closed.error_code == 0 and closed.frame_end == try longAdd(m.initial_frame, self.ledger.pcm_frames + f.quantum));
                self.call_open = false;
                self.call_sequence = try longAdd(self.call_sequence, 1);
                self.ledger.calls += 1;
                self.ledger.pcm_frames += f.quantum;
                self.ledger.max_render_call = @max(self.ledger.max_render_call, self.call_events);
            },
            else => {},
        }
    }
    fn readiness(self: *ContinuousValidation, event: w.Event) !void {
        try require(self.action != null and self.terminals == null);
        const initial = self.manifest.?;
        try require(event.sequence == try longAdd(self.sequences[2], 1) and event.sequence <= continuous_event_limit and event.incarnation == initial.incarnation and event.generation == initial.generation and event.key.interval_id == initial.readiness.interval_id);
        try require(event.anchors.acceptance_sequence > 0 and event.anchors.plan_sequence > 0 and event.anchors.acceptance_sequence <= self.sequences[1] and event.anchors.plan_sequence <= self.sequences[0]);
        try require(event.anchors.acceptance_sequence >= self.last_anchors.acceptance_sequence and event.anchors.plan_sequence >= self.last_anchors.plan_sequence);
        const plan_anchor = self.peer_anchors[0][@intCast((event.anchors.plan_sequence - 1) % 64)];
        const acceptance_anchor = self.peer_anchors[1][@intCast((event.anchors.acceptance_sequence - 1) % 64)];
        try require(plan_anchor.sequence == event.anchors.plan_sequence and acceptance_anchor.sequence == event.anchors.acceptance_sequence and plan_anchor.tick == event.key.tick_serial and acceptance_anchor.tick == event.key.tick_serial and plan_anchor.control_tick == event.key.position.control_tick and acceptance_anchor.control_tick == event.key.position.control_tick);
        try require(plan_anchor.ordinal == event.anchors.plan_ordinal and acceptance_anchor.ordinal == event.anchors.acceptance_ordinal);
        // withMusicTickV1 opens both peers before readiness; its defer closes
        // readiness before either peer. Draining a whole peer tick cannot make
        // a later tick_close available to an earlier readiness operation.
        try require(plan_anchor.kind != @intFromEnum(cw.Kind.tick_close) and acceptance_anchor.kind != @intFromEnum(sw.Kind.tick_close));
        try require(event.key.phase >= @intFromEnum(cw.Phase.collect) and event.key.phase <= @intFromEnum(cw.Phase.publish));
        try require(@intFromEnum(plan_anchor.phase) <= event.key.phase and @intFromEnum(acceptance_anchor.phase) <= event.key.phase);
        if (event.payload == .tick_open) {
            try require(plan_anchor.kind == @intFromEnum(cw.Kind.tick_open) and acceptance_anchor.kind == @intFromEnum(sw.Kind.tick_open) and event.anchors.plan_ordinal == 0 and event.anchors.acceptance_ordinal == 0 and event.key.phase == @intFromEnum(cw.Phase.collect));
            self.readiness_phase = event.key.phase;
        } else {
            try require(event.key.phase >= self.readiness_phase);
            self.readiness_phase = event.key.phase;
        }
        if (event.payload == .tick_close) try require(event.key.phase == @intFromEnum(cw.Phase.publish));
        self.last_anchors = event.anchors;
        try self.acceptThrough(event.anchors.acceptance_sequence);
        self.sequences[2] = event.sequence;
        var normalized = event;
        normalized.incarnation = 0;
        normalized.generation = 0;
        switch (normalized.payload) {
            .query_reads => |*read| read.local_measurement.frames_per_second = null,
            .throughput => |*fold| {
                fold.elapsed_ns = 0;
                fold.before.frames_per_second = null;
                fold.after.frames_per_second = null;
            },
            else => {},
        }
        longHash(&self.semantic_hashes[2], normalized);
        if (event.payload == .tick_open) {
            try require(!self.tick_open and event.key.tick_serial == try longAdd(initial.control_serial, self.ledger.ticks + 1) and self.query_output == null);
            self.tick_open = true;
            self.tick = event.key.tick_serial;
            self.tick_events = 0;
            self.tick_queries = 0;
            self.completion_closed = false;
            self.attempt = 0;
        }
        try require(self.tick_open and event.key.tick_serial == self.tick);
        self.tick_events += 1;
        if (event.payload != .tick_open and event.payload != .tick_close and event.payload != .throughput and event.payload != .query_output) {
            try require(event.key.attempt_ordinal == try longAdd(self.attempt, 1));
            self.attempt = event.key.attempt_ordinal;
        }
        if (event.payload == .reconciliation and event.payload.reconciliation.kind == .completion_pop) {
            try require(!self.completion_closed);
            if (!event.payload.reconciliation.present) self.completion_closed = true;
        } else if (event.payload != .tick_open) try require(self.completion_closed);
        switch (event.payload) {
            .query_reads => |read| {
                try require(self.query_output == null and read.representation_complete and read.error_code == 0);
                if (read.has(.measurement)) {
                    if (self.ledger.local_measurement) |previous_measurement| try require(std.meta.eql(previous_measurement, read.local_measurement));
                    self.ledger.local_measurement = read.local_measurement;
                }
                self.tick_queries += 1;
                self.query_output = event.key;
            },
            .query_output => {
                try require(self.query_output != null and std.meta.eql(self.query_output.?, event.key));
                self.query_output = null;
            },
            .supply => |supply| {
                try require(supply.error_code == 0);
                try self.ledger.availability(event.key.handle, supply.availability);
                if (supply.descriptor) |descriptor| {
                    const slot = supply.job_slot orelse return error.InvalidEvidence;
                    try require(slot < self.ledger.jobs.len and self.ledger.jobs[slot] == null and descriptor.job > self.ledger.last_job and supply.result_job == descriptor.job and supply.count != 0);
                    const value_stream = try self.ledger.stream(event.key.handle);
                    try self.ledger.noPending(event.key.handle);
                    try require(supply.ordinal == value_stream.produced);
                    const reused = self.ledger.job_returned[slot];
                    if (reused) self.ledger.job_reuses += 1;
                    self.ledger.jobs[slot] = .{ .handle = event.key.handle, .id = descriptor.job, .ordinal = supply.ordinal, .count = supply.count, .reused = reused };
                    self.ledger.last_job = descriptor.job;
                }
            },
            .throughput => |fold| {
                try require(self.ledger.pending_fold == null and fold.count != 0);
                var found = false;
                for (self.ledger.jobs) |job| if (job) |live_job| {
                    if (live_job.id == fold.job) {
                        try require(!found and live_job.count == fold.count);
                        found = true;
                    }
                };
                try require(found);
                if (self.ledger.local_measurement) |previous_measurement| try require(std.meta.eql(previous_measurement, fold.before));
                var throughput: f.streaming.prefetch.Throughput = .{ .frames_per_second = fold.before.frames_per_second, .version = fold.before.version };
                if (fold.attempted) {
                    try require(fold.elapsed_ns != 0);
                    // Match the real ignored InvalidMeasurement result
                    // (for example, an exhausted measurement version).
                    throughput.observe(fold.count, fold.elapsed_ns) catch {};
                    self.ledger.throughput_folds += 1;
                } else self.ledger.throughput_skips += 1;
                try require(throughput.version == fold.after.version and throughput.frames_per_second == fold.after.frames_per_second);
                self.ledger.local_measurement = fold.after;
                self.ledger.pending_fold = fold;
            },
            .reconciliation => |record| try self.ledger.reconcile(record, event.key),
            .stream_lifecycle => |record| try self.ledger.lifecycle(record),
            .scheduler_control => |record| try self.ledger.scheduler(record),
            .tick_close => {
                try require(self.query_output == null and event.payload.tick_close == 0 and self.tick_queries <= 8 and self.tick_events <= w.events_per_tick);
                self.ledger.max_read_tick = @max(self.ledger.max_read_tick, self.tick_events);
                self.ledger.drain_needs_tick = false;
                self.tick_open = false;
                self.ledger.ticks += 1;
            },
            else => {},
        }
    }
    fn feedCut(self: *ContinuousValidation, value: ContinuousCut) !void {
        const action = self.action orelse return error.InvalidEvidence;
        switch (value.stage) {
            .render_held => {
                try require(action.kind == .completion_pin and self.cut_stage == 0 and self.call_open and value.job == null);
                const resource = self.last_resource orelse return error.InvalidEvidence;
                try require(resource.kind == .completion_enqueue);
                self.held_group = .{ .index = resource.group_index, .generation = resource.group_generation };
                const group = try self.ledger.groupFor(self.held_group.?);
                self.held_mask = group.mask;
                try require(self.held_mask != 0 and group.completed == group.instance_mask and group.returned != group.completed);
                self.cut_stage = 1;
            },
            .worker_completed => {
                try require(action.kind == .completed_busy and self.cut_stage == 0 and value.job != null and !self.call_open);
                var found = false;
                for (self.ledger.jobs) |job| if (job) |pending| {
                    found = found or pending.id == value.job.?;
                };
                try require(found);
                try self.ledger.workerSingleBoundary();
                self.ledger.worker_busy_constraint = true;
                self.held_job = value.job;
                self.cut_stage = 1;
            },
            .control_done => {
                try require(self.cut_stage == 1 and !self.tick_open and self.ledger.ticks == self.action_ticks + 1);
                if (action.kind == .completion_pin) {
                    try require(value.job == null);
                    const group = try self.ledger.groupFor(self.held_group orelse return error.InvalidEvidence);
                    try require(group.mask == self.held_mask and self.ledger.completion_read == self.ledger.completion_write);
                } else try require(action.kind == .completed_busy and value.job != null and value.job == self.held_job);
                self.cut_stage = 2;
            },
        }
    }
    fn finalTerminals(self: *ContinuousValidation, value: ContinuousTerminals) !void {
        const closed = value.terminal orelse return error.InvalidEvidence;
        const initial = self.manifest.?;
        try validateManifestJoin(&value);
        try require(std.meta.eql(closed.manifest, initial.readiness) and std.meta.eql(value.render_terminal.manifest, initial.render));
        try require(closed.incarnation == initial.incarnation and closed.generation == initial.generation);
        try require(!closed.incomplete and closed.failure == .none and closed.dropped_events == 0 and closed.events_attempted == self.sequences[2] and closed.events_published == self.sequences[2]);
        try require(closed.ticks_opened == self.ledger.ticks and closed.ticks_closed == self.ledger.ticks and closed.final_frame == f.multi_ring_final_frame and closed.final_call_sequence == self.call_sequence and closed.final_gate == try longAdd(initial.readiness.initial_gate, self.ledger.calls) and closed.final_observation_sequence == try longAdd(initial.readiness.initial_observation_sequence, 2 * self.ledger.calls));
        inline for (.{ .{ "frontier_terminal", 0 }, .{ "acceptance_terminal", 1 } }) |item| {
            const peer = @field(value, item[0]);
            try require(peerEqual(peer, if (item[1] == 0) initial.readiness.control_frontier else initial.readiness.stream_acceptance));
            try require(!peer.incomplete and peer.failure == .none and peer.dropped_events == 0 and peer.ticks_failed == 0 and peer.ticks_opened == self.ledger.ticks and peer.ticks_closed == self.ledger.ticks and peer.events_attempted == self.sequences[item[1]] and peer.events_published == self.sequences[item[1]] and peer.reason == .owner_boundary and peer.last_tick_serial == self.peer_tick[item[1]] and peer.last_control_tick == try longAdd(initial.control_tick, self.ledger.ticks));
        }
        const render_terminal = value.render_terminal;
        try require(!render_terminal.incomplete and render_terminal.failure == .none and render_terminal.reason == .host_quiescent and render_terminal.refused_events == 0 and !render_terminal.suppressed_work);
        try require(render_terminal.events_attempted == self.sequences[3] and render_terminal.events_published == self.sequences[3] and render_terminal.calls_opened == self.ledger.calls and render_terminal.calls_closed == self.ledger.calls and render_terminal.final_frame == closed.final_frame and render_terminal.final_gate == closed.final_gate and render_terminal.final_call_sequence == closed.final_call_sequence);
    }
    fn finish(self: *const ContinuousValidation) !void {
        try require(self.prelude_done and self.terminals != null and self.cleanup != null and self.actions > 0 and self.action == null and !self.call_open and !self.tick_open and self.query_output == null and self.acceptance_read == self.sequences[1] and self.ledger.pending_fold == null and self.cut_stage == 0 and !self.ledger.drain_needs_tick);
        // Share the original same-chain lifetime and repeated physical-ring
        // obligations, rather than substituting a PCM-only second oracle.
        const legacy: LongValidation = .{ .ledger = self.ledger, .previous = self.terminals.?.terminal, .intervals = 1 };
        try legacy.finish();
    }
};

/// A single measurement source owns global query keys for the entire fresh
/// attachment. Only its fixed queue is reused; identity and monotonic cursors
/// never reset or finish at a file page or action boundary.
const ContinuousMeasurements = struct {
    facts: [w.queries_per_tick]w.MeasurementFact = undefined,
    pushed: u64 = 0,
    consumed: u64 = 0,
    last_pushed: ?o.QueryKey = null,
    failed: bool = false,
    finished: bool = false,
    fn source(self: *ContinuousMeasurements) o.MeasurementSource {
        return .{ .context = self, .select = select, .finish = finishSource };
    }
    fn push(self: *ContinuousMeasurements, fact: w.MeasurementFact) !void {
        if (self.failed or self.finished or self.consumed > self.pushed or self.pushed - self.consumed >= self.facts.len or self.pushed == std.math.maxInt(u64)) {
            self.failed = true;
            return error.InvalidEvidence;
        }
        if (self.last_pushed) |previous| try require(fact.key.interval_id == previous.interval_id and (fact.key.tick_serial > previous.tick_serial or (fact.key.tick_serial == previous.tick_serial and fact.key.attempt_ordinal > previous.attempt_ordinal)));
        self.facts[@intCast(self.pushed % self.facts.len)] = fact;
        self.pushed += 1;
        self.last_pushed = fact.key;
    }
    fn select(raw: *anyopaque, key: o.QueryKey) error{IncompleteTrace}!o.ReadinessMeasurement {
        const self: *ContinuousMeasurements = @ptrCast(@alignCast(raw));
        if (self.failed or self.finished or self.consumed == self.pushed or !std.meta.eql(self.facts[@intCast(self.consumed % self.facts.len)].key, key)) {
            self.failed = true;
            return error.IncompleteTrace;
        }
        const measurement = self.facts[@intCast(self.consumed % self.facts.len)].measurement;
        self.consumed += 1;
        return measurement;
    }
    fn finishSource(raw: *anyopaque) error{IncompleteTrace}!void {
        const self: *ContinuousMeasurements = @ptrCast(@alignCast(raw));
        if (self.failed or self.finished or self.consumed != self.pushed) return error.IncompleteTrace;
        self.finished = true;
    }
};
const ContinuousStep = struct {
    action: ContinuousAction,
    facts: [w.queries_per_tick]w.MeasurementFact = undefined,
    fact_count: usize = 0,
    tick: ?LongTickOutput = null,
    pcm: ?[f.quantum * 2]u32 = null,
    cuts: [3]ContinuousCut = undefined,
    cut_count: usize = 0,
};
const ContinuousSummary = struct {
    pcm_digest: [32]u8,
    tick_digest: [32]u8,
    cleanup: f.Cleanup,
    frame: u64,
    sequences: [4]u64,
    actions: u64,
    splits: u16,
    max_pending: usize,
};
const ContinuousReplayAudit = struct {
    error_render_joins: u32 = 0,
    joined_sequence_even: bool = false,
    drained_tail_records: u32 = 0,
    drained_pin_returns: u32 = 0,
    cleanup: ?f.Cleanup = null,
};
const ContinuousRecorder = struct {
    run: *f.Fixture,
    session: capture_control.Session,
    attached: ?Attached,
    validation: *ContinuousValidation,
    spool: ?*f.continuous_spool.Spool,
    recording_error: ?anyerror = null,
    expected: ?*const ContinuousStep = null,
    expected_cut: usize = 0,
    pcm_hash: std.crypto.hash.sha2.Sha256 = .init(.{}),
    tick_hash: std.crypto.hash.sha2.Sha256 = .init(.{}),
    ordinal: u64 = 0,
    splits: u16 = 0,
    initial_quiescence: u64 = 0,
    initial_worker_quiescence: u64 = 0,
    replay_audit: ?*ContinuousReplayAudit = null,
    draining_tail: bool = false,
    loss_reported: bool = false,
    fn record(self: *ContinuousRecorder, value: ContinuousRecord) !void {
        // Expected values are read here only, after the real operation. They
        // never reach a Planner/Worker/source/renderer setter or input object.
        switch (value) {
            .pcm_output => |pcm| {
                longHash(&self.pcm_hash, pcm);
                if (self.expected) |step| if (step.pcm == null or !std.meta.eql(step.pcm.?, pcm)) return error.OutputMismatch;
            },
            .tick_output => |tick| {
                longHash(&self.tick_hash, tick);
                if (self.expected) |step| if (step.tick == null or !std.meta.eql(step.tick.?, tick)) return error.OutputMismatch;
            },
            .cut => |cut| if (self.expected) |step| {
                if (self.expected_cut >= step.cut_count or !std.meta.eql(step.cuts[self.expected_cut], cut)) return error.OutputMismatch;
                self.expected_cut += 1;
            },
            else => {},
        }
        if (self.recording_error != null or try capture_control.failure(self.session) != .none) {
            self.diagnose(value, self.recording_error orelse error.CaptureFailed);
            return;
        }
        self.validation.feed(value) catch |err| {
            self.recording_error = err;
            try capture_control.fail(self.session, .dependency_budget);
            self.diagnose(value, err);
            if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
            return;
        };
        if (self.spool) |spool| continuousWrite(spool, value) catch |err| {
            self.recording_error = err;
            try capture_control.fail(self.session, .transport_failure);
            self.diagnose(value, err);
            return;
        };
        // A handful of explicit splits exercise open grammar obligations.
        // None closes a bridge, changes its identity, or waits for a writer.
        const split: u16 = switch (value) {
            .readiness => |event| switch (event.payload) {
                .tick_open => 1,
                .query_reads => 2,
                .throughput => 4,
                else => 0,
            },
            .render => |event| switch (event.payload) {
                .call_begin => 8,
                .stream_attempt => 16,
                else => 0,
            },
            .cut => |cut| switch (cut.stage) {
                .render_held => 32,
                .worker_completed => 64,
                else => 0,
            },
            .acceptance => |event| if (event.acceptance) |accepted| (if (accepted.publication != null) @as(u16, 256) else 0) else 0,
            else => 0,
        };
        if (split != 0 and self.splits & split == 0) {
            if (self.spool) |spool| spool.seal() catch |err| {
                self.recording_error = err;
                try capture_control.fail(self.session, .transport_failure);
                return;
            };
            self.splits |= split;
        }
    }
    fn diagnose(self: *ContinuousRecorder, value: ContinuousRecord, err: anyerror) void {
        if (self.loss_reported) return;
        self.loss_reported = true;
        // Test-host diagnostic only. These independently read counters are not
        // presented as a coherent producer frontier or recorded replay input.
        std.debug.print("RCF3 loss: action={d} record={s} failure={s} error={s} sequences={any} ticks={d} calls={d}\n", .{ self.ordinal, @tagName(std.meta.activeTag(value)), @tagName(capture_control.failure(self.session) catch .invalid_state), @errorName(err), self.validation.sequences, self.validation.ledger.ticks, self.validation.ledger.calls });
        switch (value) {
            .readiness => |event| std.debug.print("  readiness={s} sequence={d} key={any} anchors={any}\n", .{ @tagName(std.meta.activeTag(event.payload)), event.sequence, event.key, event.anchors }),
            .render => |event| std.debug.print("  render={s} sequence={d} call={d} gate={d}\n", .{ @tagName(std.meta.activeTag(event.payload)), event.sequence, event.render_call_sequence, event.gate }),
            else => {},
        }
        if (self.attached) |attached| {
            std.debug.print("  independent producer status readiness={any}\n", .{attached.readiness.status(attached.qs) catch return});
            std.debug.print("  independent producer status Render={any}\n", .{attached.render.status(attached.rs) catch return});
            std.debug.print("  independent producer status frontier={any}\n", .{attached.frontier.status(attached.cs) catch return});
            std.debug.print("  independent producer status acceptance={any}\n", .{attached.acceptance.status(attached.ss) catch return});
        }
    }
    fn drainControl(self: *ContinuousRecorder) !void {
        const attached = &self.attached.?;
        // Pending acceptance owns copies, but visibility only advances when
        // readiness reaches the exact publication anchor. File order alone
        // never promotes the later acceptance to an earlier causal read.
        while (try attached.frontier.pop(attached.cs)) |event| try self.record(.{ .frontier = event });
        while (try attached.acceptance.pop(attached.ss)) |event| try self.record(.{ .acceptance = event });
        while (try attached.readiness.pop(attached.qs)) |event| try self.record(.{ .readiness = event });
    }
    fn drainRender(self: *ContinuousRecorder) !void {
        const attached = &self.attached.?;
        while (try attached.render.pop(attached.rs)) |event| {
            if (self.draining_tail) if (self.replay_audit) |audit| {
                audit.drained_tail_records += 1;
                if (event.payload == .resource and event.payload.resource.kind == .group_pin_return) audit.drained_pin_returns += 1;
            };
            try self.record(.{ .render = event });
        }
    }
    fn pump(self: *ContinuousRecorder) !void {
        try self.run.pump();
        try self.drainControl();
        try self.record(.{ .tick_output = longTickOutput(self.run) });
    }
    fn emitPcm(self: *ContinuousRecorder, samples: []const f32) !void {
        try require(samples.len == f.quantum * 2);
        var bits: [f.quantum * 2]u32 = undefined;
        for (samples, &bits) |sample, *out| out.* = @bitCast(sample);
        try self.record(.{ .pcm_output = bits });
    }
    fn act(self: *ContinuousRecorder, kind: LongAction) !void {
        self.ordinal = try longAdd(self.ordinal, 1);
        try require(self.ordinal <= continuous_action_limit);
        self.expected_cut = 0;
        try self.record(.{ .action = .{ .ordinal = self.ordinal, .kind = kind } });
        const run = self.run;
        switch (kind) {
            .target => _ = try run.owner.submitV1(run.bank_ref.?, .{ .set_state = .{ .state = f.target_state } }),
            .source => _ = try run.owner.submitV1(run.bank_ref.?, .{ .set_state = .{ .state = f.source_state } }),
            .worker_drain => try run.workerDrain(),
            .tick => try self.pump(),
            .render => {
                var samples: [f.quantum * 2]f32 = undefined;
                run.renderer.render(&samples, f.quantum, 2);
                try self.drainRender();
                try self.emitPcm(&samples);
            },
            .completion_pin => {
                var cut: LongCut = .{ .run = run };
                run.renderer.test_group_release_hook = .{ .context = &cut, .call = LongCut.pin };
                const renderer = try std.Thread.spawn(.{}, LongCut.render, .{&cut});
                var joined = false;
                defer {
                    cut.abort.store(true, .release);
                    cut.release.store(true, .release);
                    if (!joined) {
                        renderer.join();
                        if (self.replay_audit) |audit| {
                            audit.error_render_joins += 1;
                            audit.joined_sequence_even = run.renderer.callObservation().sequence & 1 == 0;
                        }
                    }
                    run.renderer.test_group_release_hook = null;
                }
                if (!cut.wait("held")) return error.InterleaveTimeout;
                try self.drainRender();
                try self.record(.{ .cut = .{ .stage = .render_held } });
                try self.pump();
                try self.record(.{ .cut = .{ .stage = .control_done } });
                cut.release.store(true, .release);
                renderer.join();
                joined = true;
                try require(cut.pins == 2 and !cut.abort.load(.acquire));
                try self.drainRender();
                try self.emitPcm(&cut.pcm);
            },
            .completed_busy => {
                var cut: LongCut = .{ .run = run };
                run.service.test_worker_stage_hook = .{ .context = &cut, .call = LongCut.worker };
                const dispatch = try run.workerDispatch();
                var waited = false;
                defer {
                    cut.abort.store(true, .release);
                    cut.release.store(true, .release);
                    if (!waited) _ = run.workerWait(dispatch) catch false;
                    run.service.test_worker_stage_hook = null;
                }
                if (!cut.wait("held")) return error.InterleaveTimeout;
                try require(cut.job != 0);
                try self.record(.{ .cut = .{ .stage = .worker_completed, .job = cut.job } });
                try self.pump();
                try self.record(.{ .cut = .{ .stage = .control_done, .job = cut.job } });
                cut.release.store(true, .release);
                try require(try run.workerWait(dispatch));
                waited = true;
                run.worker_jobs += 1;
                try require(!cut.abort.load(.acquire));
            },
        }
        if (self.expected) |step| if (self.expected_cut != step.cut_count) return error.OutputMismatch;
        try self.record(.{ .action_end = self.ordinal });
        if (kind == .worker_drain and self.splits & 128 == 0 and self.recording_error == null and try capture_control.failure(self.session) == .none) {
            if (self.spool) |spool| spool.seal() catch |err| {
                self.recording_error = err;
                try capture_control.fail(self.session, .transport_failure);
                return;
            };
            self.splits |= 128;
        }
    }
    fn close(self: *ContinuousRecorder) !void {
        if (self.attached == null) return;
        // The only post-setup lifecycle rendezvous in this capture. Successful
        // live detach while arbitrary playback continues is unsupported.
        try require(self.run.renderer.device_quiescence_incarnation == self.initial_quiescence and self.run.worker_quiescence_calls == self.initial_worker_quiescence);
        try self.run.workerQuiescent();
        const attached = &self.attached.?;
        const token = try self.run.renderer.acquireDeviceQuiescence();
        defer self.run.renderer.releaseDeviceQuiescence(token) catch unreachable;
        // An error inside a held action releases/joins Render in that action's
        // defer. Its genuine tail must drain before terminal lookup/detach.
        self.draining_tail = true;
        try self.drainRender();
        self.draining_tail = false;
        try self.run.control.closeReadinessWitness(attached.qs, self.run.renderer, token);
        try self.drainControl();
        const terminal = (try attached.readiness.terminal(attached.qs)).?;
        try self.run.control.detachReadinessWitness(attached.qs);
        try self.run.renderer.closeRenderCausalWitness(token, attached.rs);
        try self.run.control.closeControlFrontierWitness(attached.cs);
        try self.run.control.closeStreamAcceptanceWitness(attached.ss);
        // No new operation runs here; close only publishes separate terminals.
        const terminals: ContinuousTerminals = .{ .terminal = terminal, .frontier_terminal = (try attached.frontier.terminal(attached.cs)).?, .acceptance_terminal = (try attached.acceptance.terminal(attached.ss)).?, .render_terminal = (try attached.render.terminal(attached.rs)).? };
        try self.run.renderer.detachRenderCausalWitness(token, attached.rs);
        try self.run.control.detachControlFrontierWitness(attached.cs);
        try self.run.control.detachStreamAcceptanceWitness(attached.ss);
        a.destroy(attached.readiness);
        a.destroy(attached.frontier);
        a.destroy(attached.acceptance);
        a.destroy(attached.render);
        self.attached = null;
        try self.record(.{ .terminals = terminals });
    }
};
fn continuousWrite(spool: *f.continuous_spool.Spool, record: ContinuousRecord) !void {
    const length = canonicalLength(record);
    try require(length <= continuous_record_max);
    const reservation = try spool.reserveRecord(4 + length);
    const bytes = try spool.writable(reservation);
    var encoder: LongEncoder = .{ .bytes = bytes };
    try encoder.put(@as(u32, @intCast(length)));
    try encoder.put(record);
    try require(encoder.offset == length + 4);
    try spool.commitRecord(reservation, encoder.offset);
}
const ContinuousReader = struct {
    source: f.continuous_spool.Reader,
    bytes: []u8,
    page: []const u8 = &.{},
    offset: usize = 0,
    records: u64 = 0,
    fn init(spool: *const f.continuous_spool.Spool, bytes: []u8) !ContinuousReader {
        try require(bytes.len == 64 * 1024);
        return .{ .source = try f.continuous_spool.Reader.init(spool), .bytes = bytes };
    }
    fn next(self: *ContinuousReader) !?ContinuousRecord {
        if (self.offset == self.page.len) {
            self.page = try self.source.nextPage(self.bytes) orelse {
                try require(self.records == self.source.terminal_record_count);
                return null;
            };
            self.offset = 0;
        }
        try require(self.records < continuous_record_limit and self.page.len - self.offset >= 4);
        const length = std.mem.readInt(u32, self.page[self.offset..][0..4], .little);
        self.offset += 4;
        try require(length > 0 and length <= continuous_record_max and length <= self.page.len - self.offset);
        var decoder: LongDecoder = .{ .bytes = self.page[self.offset..][0..length] };
        const record = try decoder.get(ContinuousRecord);
        try require(decoder.offset == length);
        self.offset += length;
        self.records += 1;
        return record;
    }
    fn step(self: *ContinuousReader, first: ContinuousAction, output: *ContinuousStep) !void {
        output.* = .{ .action = first };
        while (try self.next()) |record| switch (record) {
            .readiness => |event| if (event.payload == .query_reads) {
                try require(output.fact_count < output.facts.len);
                output.facts[output.fact_count] = .{ .key = event.key, .measurement = event.payload.query_reads.selected_measurement };
                output.fact_count += 1;
            },
            .tick_output => |tick| {
                try require(output.tick == null);
                output.tick = tick;
            },
            .pcm_output => |pcm| {
                try require(output.pcm == null);
                output.pcm = pcm;
            },
            .cut => |cut| {
                try require(output.cut_count < output.cuts.len);
                output.cuts[output.cut_count] = cut;
                output.cut_count += 1;
            },
            .action_end => |ordinal| {
                try require(ordinal == first.ordinal);
                return;
            },
            .frontier, .acceptance, .render => {},
            else => return error.InvalidEvidence,
        };
        return error.InvalidEvidence;
    }
};
fn continuousBegin(recorder: *ContinuousRecorder, prelude: *const f.PreludeAcceptance) !void {
    recorder.initial_quiescence = recorder.run.renderer.device_quiescence_incarnation;
    recorder.initial_worker_quiescence = recorder.run.worker_quiescence_calls;
    const attached = recorder.attached.?;
    try recorder.record(.{ .manifest = .{ .descriptor = recorder.session.descriptor, .readiness = attached.readiness.manifest, .render = attached.render.manifest, .incarnation = attached.qs.incarnation, .generation = attached.qs.generation, .control_tick = recorder.run.control.stream_control_tick, .control_serial = recorder.run.control.tick_v1.next - 1, .worker_dispatch = recorder.run.worker_request.load(.acquire) } });
    try recorder.record(.{ .prelude = .{ .meta = prelude.meta, .terminal = prelude.terminal, .count = @intCast(prelude.count) } });
    for (prelude.events[0..prelude.count]) |event| try recorder.record(.{ .prelude_acceptance = event });
    try recorder.record(.{ .prelude_end = {} });
}
fn continuousRecipe(recorder: *ContinuousRecorder) !void {
    try recorder.act(.target);
    try recorder.act(.tick);
    try recorder.act(.worker_drain);
    try recorder.act(.tick);
    while (recorder.run.renderer.renderFrame() < handoff_frame) try recorder.act(.render);
    try recorder.act(.completion_pin);
    try recorder.act(.completed_busy);
    try recorder.act(.worker_drain);
    try recorder.act(.tick);
    try recorder.act(.source);
    try recorder.act(.tick);
    try recorder.act(.worker_drain);
    try recorder.act(.tick);
    try recorder.act(.worker_drain);
    try recorder.act(.tick);
    while (recorder.run.renderer.renderFrame() < f.multi_ring_final_frame) {
        try recorder.act(.render);
        if (recorder.run.renderer.renderFrame() % 256 == 0) {
            try recorder.act(.worker_drain);
            try recorder.act(.tick);
        }
    }
}
const ContinuousWriterHold = struct {
    entered: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
    fn hook(raw: *anyopaque, event: f.continuous_spool.Event) !void {
        if (event != .lease_acquired) return;
        const self: *ContinuousWriterHold = @ptrCast(@alignCast(raw));
        if (self.entered.swap(true, .acq_rel)) return;
        while (!self.release.load(.acquire)) std.Thread.yield() catch {};
    }
    fn wait(self: *ContinuousWriterHold) !void {
        const begin = std.Io.Clock.awake.now(t.io);
        while (!self.entered.load(.acquire)) {
            if (begin.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 5 * std.time.ns_per_s) return error.InterleaveTimeout;
            std.Thread.yield() catch {};
        }
    }
};
fn continuousOriginal(spool: *f.continuous_spool.Spool, allow_incomplete: bool, held: ?*ContinuousWriterHold) !ContinuousSummary {
    const prelude = try a.create(f.PreludeAcceptance);
    defer a.destroy(prelude);
    prelude.* = .{};
    const validation = try a.create(ContinuousValidation);
    defer a.destroy(validation);
    validation.* = .{};
    const run = try f.Fixture.create(.{ .prelude_acceptance = prelude });
    var finished = false;
    defer if (!finished) {
        _ = run.finish() catch unreachable;
    };
    const attached = try Attached.initContinuous(run, null, spool.session);
    var recorder: ContinuousRecorder = .{ .run = run, .session = spool.session, .attached = attached, .validation = validation, .spool = spool };
    defer recorder.close() catch unreachable;
    defer if (held) |hold| hold.release.store(true, .release);
    try continuousBegin(&recorder, prelude);
    if (held) |hold| {
        // This is initial setup only. The actual audio/action producer below
        // never waits for disk or retries a page reservation.
        try spool.seal();
        try hold.wait();
    }
    try continuousRecipe(&recorder);
    const frame = run.renderer.renderFrame();
    try require(frame == f.multi_ring_final_frame);
    try recorder.close();
    const cleanup = try run.finish();
    finished = true;
    try recorder.record(.{ .cleanup = cleanup });
    try recorder.record(.{ .end = {} });
    var summary: ContinuousSummary = .{ .pcm_digest = undefined, .tick_digest = undefined, .cleanup = cleanup, .frame = frame, .sequences = validation.sequences, .actions = recorder.ordinal, .splits = recorder.splits, .max_pending = validation.pending_high_water };
    recorder.pcm_hash.final(&summary.pcm_digest);
    recorder.tick_hash.final(&summary.tick_digest);
    if (held) |hold| {
        try require(try capture_control.failure(spool.session) != .none and !spool.snapshot().joined and !spool.snapshot().writer_returned);
        hold.release.store(true, .release);
    }
    const complete = recorder.recording_error == null and try capture_control.failure(spool.session) == .none;
    if (complete) {
        try validation.finish();
        try require(validation.ended and recorder.splits == 511);
        try spool.finish(true);
    } else {
        try t.expectError(error.CaptureFailed, spool.finish(false));
        if (!allow_incomplete) return recorder.recording_error orelse error.CaptureFailed;
        inline for (std.meta.tags(capture_control.Producer)) |producer| try require(try capture_control.acknowledgement(spool.session, producer) != null);
    }
    try require(spool.snapshot().joined and spool.snapshot().writer_returned);
    return summary;
}
fn continuousPreflight(spool: *const f.continuous_spool.Spool, validation: *ContinuousValidation, bytes: []u8) !void {
    validation.* = .{};
    var reader = try ContinuousReader.init(spool, bytes);
    while (try reader.next()) |record| {
        if (record == .manifest) try require(std.meta.eql(record.manifest.descriptor, reader.source.descriptor));
        try validation.feed(record);
    }
    try require(validation.ended);
    try validation.finish();
}
fn continuousReplay(spool: *const f.continuous_spool.Spool) !void {
    return continuousReplayWithAudit(spool, null);
}
fn continuousReplayWithAudit(spool: *const f.continuous_spool.Spool, audit: ?*ContinuousReplayAudit) !void {
    const bytes = try a.alloc(u8, 64 * 1024);
    defer a.free(bytes);
    const expected = try a.create(ContinuousValidation);
    defer a.destroy(expected);
    // Every byte and the supported recorded program-order/resource obligations
    // are checked before fresh owner construction. Plausible fabricated
    // same-phase chronology still requires fresh semantic equality below.
    try continuousPreflight(spool, expected, bytes);
    const actual = try a.create(ContinuousValidation);
    defer a.destroy(actual);
    actual.* = .{};
    const prelude = try a.create(f.PreludeAcceptance);
    defer a.destroy(prelude);
    prelude.* = .{};
    const run = try f.Fixture.create(.{ .read_delay_ns = 1000, .prelude_acceptance = prelude });
    var finished = false;
    defer if (!finished) {
        const cleanup = run.finish() catch unreachable;
        if (audit) |result| result.cleanup = cleanup;
    };
    var pin: capture_control.PinFailureAtomic = .{};
    const session = try pin.initExclusive(continuous_interval);
    var measurements: ContinuousMeasurements = .{};
    const attached = try Attached.initContinuous(run, measurements.source(), session);
    var recorder: ContinuousRecorder = .{ .run = run, .session = session, .attached = attached, .validation = actual, .spool = null, .replay_audit = audit };
    defer recorder.close() catch unreachable;
    try validateFreshBinding(expected.manifest.?.readiness, attached.readiness.manifest);
    try compareLongPrelude(&expected.prelude, prelude);
    try continuousBegin(&recorder, prelude);
    var reader = try ContinuousReader.init(spool, bytes);
    var prefix_done = false;
    var suffix = false;
    var step: ContinuousStep = undefined;
    while (try reader.next()) |record| {
        if (!prefix_done) {
            if (record == .prelude_end) prefix_done = true;
            continue;
        }
        if (record == .action) {
            try require(!suffix);
            try reader.step(record.action, &step);
            for (step.facts[0..step.fact_count]) |fact| try measurements.push(fact);
            recorder.expected = &step;
            try recorder.act(step.action.kind);
            recorder.expected = null;
            try require(recorder.ordinal == step.action.ordinal and measurements.consumed == measurements.pushed);
        } else {
            try require(record == .terminals or record == .cleanup or record == .end);
            suffix = true;
        }
    }
    try require(prefix_done and suffix and run.renderer.renderFrame() == f.multi_ring_final_frame);
    try recorder.close();
    try require(measurements.finished and !measurements.failed and measurements.consumed == measurements.pushed);
    try require(run.reads > 0 and run.delayed_reads > 0 and !run.service.replay_mode and run.service.clock != null and run.service.throughput.frames_per_second != null);
    const cleanup = try run.finish();
    finished = true;
    try recorder.record(.{ .cleanup = cleanup });
    try recorder.record(.{ .end = {} });
    if (recorder.recording_error) |err| return err;
    try require(actual.ended and try capture_control.failure(session) == .none);
    try actual.finish();
    try t.expectEqualDeep(expected.cleanup.?, cleanup);
    try t.expectEqualDeep(expected.sequences, actual.sequences);
    try t.expectEqualDeep(expected.semanticDigests(), actual.semanticDigests());
}

const ContinuousMutation = enum { unchanged, omit_read, duplicate_read, reorder_reads, stale_session, changed_budget, missing_empty_prefix, corrupt_comparator, omit_end, stale_anchor, changed_ordinal, shifted_control_tick, rebound_busy_job, repacked_count, future_plan_anchor, corrupt_held_tick };
// Offline malformed-file construction only. Real capture never calls this
// pacer and still fails permanently on its first nonblocking PoolFull.
const ContinuousCloneWriter = struct {
    target: *f.continuous_spool.Spool,
    used: usize = 0,
    sealed_pages: u64 = 0,
    wait_steps: u64 = 0,
    fn prepare(self: *ContinuousCloneWriter, length: usize) !void {
        try require(length > 0 and length <= 64 * 1024);
        if (length > 64 * 1024 - self.used) {
            try self.target.seal();
            self.sealed_pages = try longAdd(self.sealed_pages, 1);
            const began = std.Io.Clock.awake.now(t.io);
            while (true) {
                const progress = self.target.snapshot();
                if (progress.failure != .none) return error.CaptureFailed;
                if (progress.confirmed_pages >= self.sealed_pages) break;
                if (self.wait_steps == 1024 * 1024) return error.CloneWorkBudget;
                self.wait_steps += 1;
                if (began.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 5 * std.time.ns_per_s) return error.CloneWriterTimeout;
                try std.Io.sleep(t.io, .fromNanoseconds(50_000), .awake);
            }
            // Confirmation precedes lease release, so it is NOT a free-cell
            // assertion. Ordered consumption leaves at most that one lease
            // plus the next filling page, within the same four-cell pool.
            self.used = 0;
        }
        self.used += length;
    }
    fn write(self: *ContinuousCloneWriter, record: ContinuousRecord) !void {
        try self.prepare(4 + canonicalLength(record));
        try continuousWrite(self.target, record);
    }
};
fn continuousClone(source: *const f.continuous_spool.Spool, target: *f.continuous_spool.Spool, mutation: ContinuousMutation, scratch: []u8) !void {
    var reader = try ContinuousReader.init(source, scratch);
    var writer: ContinuousCloneWriter = .{ .target = target };
    var changed = false;
    var delayed: ?w.Event = null;
    var repacked: ?ContinuousRecord = null;
    var future_anchor: ?struct { tick: u64, sequence: u64, ordinal: u64 } = null;
    var clone_action: ?LongAction = null;
    while (try reader.next()) |original| {
        var record = original;
        // A re-encoded test container owns independent pinned failure state.
        // Rebind only its outer descriptor, consistently with file headers;
        // original observer identities and causal event keys stay unchanged.
        // This does not prove preservation of the original capture identity.
        if (record == .manifest) record.manifest.descriptor = target.session.descriptor;
        if (record == .action) clone_action = record.action.kind;
        if (!changed) switch (mutation) {
            .unchanged => changed = true,
            .future_plan_anchor => {
                if (record == .frontier and record.frontier.kind == .tick_close and future_anchor == null) future_anchor = .{ .tick = record.frontier.tick_serial, .sequence = record.frontier.sequence, .ordinal = record.frontier.query_ordinal };
                if (record == .readiness) if (future_anchor) |future| {
                    if (record.readiness.key.tick_serial == future.tick) {
                        record.readiness.anchors.plan_sequence = future.sequence;
                        record.readiness.anchors.plan_ordinal = future.ordinal;
                        if (record.readiness.payload == .tick_close) changed = true;
                    }
                };
            },
            .corrupt_held_tick => if (clone_action == .completion_pin and record == .tick_output) {
                record.tick_output.next_plan ^= 1;
                changed = true;
            },
            .repacked_count => {
                if (repacked) |first| {
                    // Valid page/file hashes and a valid transport count, but
                    // two canonical envelopes occupy one committed record.
                    const one = canonicalLength(first);
                    const two = canonicalLength(record);
                    try writer.prepare(8 + one + two);
                    const reservation = try target.reserveRecord(8 + one + two);
                    var encoder: LongEncoder = .{ .bytes = try target.writable(reservation) };
                    try encoder.put(@as(u32, @intCast(one)));
                    try encoder.put(first);
                    try encoder.put(@as(u32, @intCast(two)));
                    try encoder.put(record);
                    try target.commitRecord(reservation, encoder.offset);
                    changed = true;
                    repacked = null;
                } else repacked = record;
                continue;
            },
            .omit_read => if (record == .readiness) {
                changed = true;
                continue;
            },
            .duplicate_read => if (record == .readiness) {
                try writer.write(record);
                changed = true;
            },
            .reorder_reads => if (record == .readiness) {
                if (delayed) |event| {
                    try writer.write(record);
                    record = .{ .readiness = event };
                    delayed = null;
                    changed = true;
                } else {
                    delayed = record.readiness;
                    continue;
                }
            },
            .stale_session => if (record == .readiness) {
                record.readiness.generation += 1;
                changed = true;
            },
            .changed_budget => if (record == .manifest) {
                record.manifest.descriptor.event_limit -= 1;
                changed = true;
            },
            .missing_empty_prefix => if (record == .render and record.render.payload == .stream_attempt and record.render.payload.stream_attempt.result == .empty) {
                changed = true;
                continue;
            },
            .corrupt_comparator => if (record == .pcm_output) {
                record.pcm_output[0] ^= 1;
                changed = true;
            },
            .omit_end => if (record == .end) {
                changed = true;
                continue;
            },
            .stale_anchor => if (record == .readiness and record.readiness.payload == .query_reads) {
                record.readiness.anchors.plan_sequence = 0;
                changed = true;
            },
            .changed_ordinal => if (record == .readiness and record.readiness.payload == .query_reads) {
                record.readiness.anchors.plan_ordinal += 1;
                changed = true;
            },
            .shifted_control_tick => if (record == .frontier) {
                record.frontier.control_tick += 1;
                changed = true;
            },
            .rebound_busy_job => if (record == .cut and record.cut.stage == .control_done and record.cut.job != null) {
                record.cut.job.? += 1;
                changed = true;
            },
        };
        try writer.write(record);
    }
    try require(changed and delayed == null and repacked == null);
    try target.finish(true);
}

test "readiness causal RCF3 one continuous attachment reconstructs real Opus across pages and physical rings" {
    var pin: capture_control.PinFailureAtomic = .{};
    const spool = try f.continuous_spool.Spool.create(try pin.initExclusive(continuous_interval));
    defer spool.deinit();
    const summary = try continuousOriginal(spool, false, null);
    // Minimum record counts describe this workload's coverage, not RCF3 validity.
    try require(summary.sequences[2] > 0 and summary.sequences[3] > 4096 and spool.pages_written > 4 and spool.bytes_written < long_max_bytes and summary.splits == 511);
    try continuousReplay(spool);
    const bridge_bytes = w.bridge_bytes + cw.bridge_bytes + sw.bridge_bytes + rw.bridge_bytes;
    const named_capture_storage = bridge_bytes + capture_control.shared_control_bytes + f.continuous_spool.fixed_spool_bytes + @sizeOf(ContinuousValidation) + @sizeOf(f.PreludeAcceptance) + @sizeOf(ContinuousRecorder);
    // Named owned objects only. This excludes engine/decoder/compiler memory,
    // incidental stack spills and OS thread stacks; it is not a stack bound.
    std.debug.print("RCF3 named storage: bridges={d} shared={d} pending={d} prelude={d} recorder={d} reader={d} scratch={d} capture-sum={d}\n", .{ bridge_bytes, capture_control.shared_control_bytes, @sizeOf([sw.slot_capacity]sw.Event), @sizeOf(f.PreludeAcceptance), @sizeOf(ContinuousRecorder), @sizeOf(ContinuousReader), 64 * 1024, named_capture_storage });
    std.debug.print("RCF3 continuous: frames={d} PCM-bytes={d} pages={d} file-bytes={d} events={any} actions={d} pending-max={d} pool={d} spool={d} ledger={d} step={d} canonical-max={d}\n", .{ summary.frame, (summary.frame - f.prelude_frames) * 8, spool.pages_written, spool.bytes_written, summary.sequences, summary.actions, summary.max_pending, f.continuous_spool.encoded_pool_bytes, f.continuous_spool.fixed_spool_bytes, @sizeOf(ContinuousValidation), @sizeOf(ContinuousStep), continuous_record_max });
}

test "readiness causal RCF3 preflight rejects broken dependencies identities budgets and withheld comparator corruption" {
    var pin: capture_control.PinFailureAtomic = .{};
    const session = try pin.initExclusive(continuous_interval);
    const source = try f.continuous_spool.Spool.create(session);
    defer source.deinit();
    _ = try continuousOriginal(source, false, null);
    const bytes = try a.alloc(u8, 64 * 1024);
    defer a.free(bytes);
    const validation = try a.create(ContinuousValidation);
    defer a.destroy(validation);
    inline for (std.meta.tags(ContinuousMutation)) |mutation| {
        var changed_pin: capture_control.PinFailureAtomic = .{};
        const changed = try f.continuous_spool.Spool.create(try changed_pin.initExclusive(continuous_interval));
        defer changed.deinit();
        try continuousClone(source, changed, mutation, bytes);
        try require(try capture_control.failure(session) == .none);
        if (mutation == .unchanged) {
            try continuousPreflight(changed, validation, bytes);
            try require(!capture_control.sameSession(session, changed.session));
        } else if (mutation == .corrupt_held_tick) {
            try continuousPreflight(changed, validation, bytes);
            var audit: ContinuousReplayAudit = .{};
            try t.expectError(error.OutputMismatch, continuousReplayWithAudit(changed, &audit));
            const cleanup = audit.cleanup orelse return error.InvalidEvidence;
            try require(audit.error_render_joins == 1 and audit.joined_sequence_even and audit.drained_tail_records > 0 and audit.drained_pin_returns > 0 and cleanup.leases == 0 and cleanup.instances == 0 and cleanup.opens == cleanup.closes);
        } else if (mutation == .corrupt_comparator) {
            // Comparator alteration is allowed by causal preflight, has no
            // path to a driving fact, and fails only after real fresh Render.
            try continuousPreflight(changed, validation, bytes);
            try t.expectError(error.OutputMismatch, continuousReplay(changed));
        } else try t.expectError(error.InvalidEvidence, continuousPreflight(changed, validation, bytes));
    }
}

test "readiness causal RCF3 held or failed writer stops evidence while real audio and cleanup continue" {
    var baseline_pin: capture_control.PinFailureAtomic = .{};
    const baseline = try f.continuous_spool.Spool.create(try baseline_pin.initExclusive(continuous_interval));
    defer baseline.deinit();
    const expected = try continuousOriginal(baseline, false, null);
    var held_pin: capture_control.PinFailureAtomic = .{};
    var hold: ContinuousWriterHold = .{};
    var hooks: f.continuous_spool.TestingHooks = .{ .context = &hold, .on_event = ContinuousWriterHold.hook };
    const held = try f.continuous_spool.Spool.createWithOptions(try held_pin.initExclusive(continuous_interval), .{ .testing_hooks = &hooks });
    defer held.deinit();
    defer hold.release.store(true, .release);
    const actual = try continuousOriginal(held, true, &hold);
    try t.expectEqualDeep(expected.pcm_digest, actual.pcm_digest);
    try t.expectEqualDeep(expected.tick_digest, actual.tick_digest);
    try t.expectEqualDeep(expected.cleanup, actual.cleanup);
    try require(actual.frame == expected.frame and actual.actions == expected.actions and held.snapshot().failure == .queue_full and held.snapshot().maximum_cells_in_use == 4);
    try t.expectError(error.IncompleteSpool, f.continuous_spool.Reader.init(held));
    const Fault = struct {
        fn write(_: *anyopaque, _: u64, _: usize) f.continuous_spool.WriteAction {
            return .write_then_fail;
        }
    };
    var failed_pin: capture_control.PinFailureAtomic = .{};
    var dummy: u8 = 0;
    var failed_hooks: f.continuous_spool.TestingHooks = .{ .context = &dummy, .before_write = Fault.write };
    const failed = try f.continuous_spool.Spool.createWithOptions(try failed_pin.initExclusive(continuous_interval), .{ .testing_hooks = &failed_hooks });
    defer failed.deinit();
    const failed_actual = try continuousOriginal(failed, true, null);
    try t.expectEqualDeep(expected.pcm_digest, failed_actual.pcm_digest);
    try t.expectEqualDeep(expected.tick_digest, failed_actual.tick_digest);
    try t.expectEqualDeep(expected.cleanup, failed_actual.cleanup);
    try require(failed_actual.frame == expected.frame and failed.snapshot().failure == .writer_failure and failed.snapshot().state == .failed);
    try t.expectError(error.IncompleteSpool, f.continuous_spool.Reader.init(failed));
}

test "readiness continuous runtime wrappers reject mixed stale and rebound peers without changing bindings" {
    const run = try f.Fixture.create(.{});
    defer _ = run.finish() catch unreachable;
    const cb = try a.create(cw.Bridge);
    cb.* = .{};
    const sb = try a.create(sw.Bridge);
    sb.* = .{};
    const rb = try a.create(rw.Bridge);
    rb.* = .{};
    const qb = try a.create(w.Bridge);
    qb.* = .{};
    var transferred = false;
    defer if (!transferred) {
        a.destroy(qb);
        a.destroy(rb);
        a.destroy(sb);
        a.destroy(cb);
    };
    var good_pin: capture_control.PinFailureAtomic = .{};
    const good = try good_pin.initExclusive(continuous_interval);
    var other_pin: capture_control.PinFailureAtomic = .{};
    const other = try other_pin.initExclusive(continuous_interval);
    try cb.configureContinuous(good);
    const old_owner = run.control.control_frontier_owner_identity;
    good_pin.descriptor.version += 1;
    try t.expectError(error.StaleSession, run.control.attachControlFrontierWitness(cb, continuous_interval));
    try require(run.control.control_frontier_binding == null and run.control.control_frontier_owner_identity == old_owner and !good_pin.producer_bound[0]);
    good_pin.descriptor.version -= 1;
    const cs = try run.control.attachControlFrontierWitness(cb, continuous_interval);
    var frontier_live = true;
    defer if (frontier_live) {
        run.control.closeControlFrontierWitness(cs) catch unreachable;
        while ((cb.pop(cs) catch unreachable) != null) {}
        run.control.detachControlFrontierWitness(cs) catch unreachable;
    };
    const prior_frontier = try cb.status(cs);
    try t.expectError(error.InvalidState, run.control.attachStreamAcceptanceWitness(sb, continuous_interval));
    try require(run.control.stream_acceptance_binding == null);
    try t.expectEqualDeep(prior_frontier, try cb.status(cs));
    try sb.configureContinuous(other);
    try t.expectError(error.StaleSession, run.control.attachStreamAcceptanceWitness(sb, continuous_interval));
    try require(run.control.stream_acceptance_binding == null and !other_pin.producer_bound[1]);
    try sb.configureContinuous(good);
    const ss = try run.control.attachStreamAcceptanceWitness(sb, continuous_interval);
    var acceptance_live = true;
    defer if (acceptance_live) {
        run.control.closeStreamAcceptanceWitness(ss) catch unreachable;
        while ((sb.pop(ss) catch unreachable) != null) {}
        run.control.detachStreamAcceptanceWitness(ss) catch unreachable;
    };
    const token = try run.renderer.acquireDeviceQuiescence();
    var token_live = true;
    defer if (token_live) run.renderer.releaseDeviceQuiescence(token) catch unreachable;
    const prior_acceptance = try sb.status(ss);
    try t.expectError(error.InvalidState, run.renderer.attachRenderCausalWitness(rb, token, continuous_interval));
    try require(run.renderer.render_causal_binding == null and !run.control.render_causal_attached);
    try rb.configureContinuous(other);
    try t.expectError(error.StaleSession, run.renderer.attachRenderCausalWitness(rb, token, continuous_interval));
    try require(run.renderer.render_causal_binding == null and !other_pin.producer_bound[3]);
    try t.expectEqualDeep(prior_frontier, try cb.status(cs));
    try t.expectEqualDeep(prior_acceptance, try sb.status(ss));
    try rb.configureContinuous(good);
    const rs = try run.renderer.attachRenderCausalWitness(rb, token, continuous_interval);
    var render_live = true;
    defer if (render_live) {
        run.renderer.closeRenderCausalWitness(token, rs) catch unreachable;
        while ((rb.pop(rs) catch unreachable) != null) {}
        run.renderer.detachRenderCausalWitness(token, rs) catch unreachable;
    };
    const prior_render = try rb.status(rs);
    try t.expectError(error.InvalidState, run.control.attachReadinessWitness(qb, run.renderer, token, continuous_interval));
    try require(run.control.readiness_binding == null and !run.service.readiness_attached);
    try qb.configureContinuous(other);
    try t.expectError(error.StaleSession, run.control.attachReadinessWitness(qb, run.renderer, token, continuous_interval));
    try require(run.control.readiness_binding == null and !other_pin.producer_bound[2] and !run.service.readiness_attached);
    try t.expectEqualDeep(prior_render, try rb.status(rs));
    try qb.configureContinuous(good);
    const qs = try run.control.attachReadinessWitness(qb, run.renderer, token, continuous_interval);
    try run.renderer.releaseDeviceQuiescence(token);
    token_live = false;
    var attached: Attached = .{ .readiness = qb, .frontier = cb, .acceptance = sb, .render = rb, .qs = qs, .cs = cs, .ss = ss, .rs = rs };
    const evidence = try a.create(Evidence);
    defer a.destroy(evidence);
    evidence.* = .{};
    try attached.close(run, evidence);
    transferred = true;
    frontier_live = false;
    acceptance_live = false;
    render_live = false;
    try require(run.control.control_frontier_binding == null and run.control.stream_acceptance_binding == null and run.control.readiness_binding == null and run.renderer.render_causal_binding == null);
}

test "readiness continuous partial setup unwinds attached peers and cannot reuse a consumed shared session" {
    const run = try f.Fixture.create(.{});
    defer _ = run.finish() catch unreachable;
    var pin: capture_control.PinFailureAtomic = .{};
    const session = try pin.initExclusive(continuous_interval);
    const token = try run.renderer.acquireDeviceQuiescence();
    try t.expectError(error.DrainPending, Attached.initContinuous(run, null, session));
    try require(run.control.control_frontier_binding == null and run.control.stream_acceptance_binding == null and run.control.readiness_binding == null and run.renderer.render_causal_binding == null and !run.control.render_causal_attached);
    try run.renderer.releaseDeviceQuiescence(token);
    try require(try capture_control.failure(session) != .none and pin.producer_bound[0] and pin.producer_bound[1] and !pin.producer_bound[2] and !pin.producer_bound[3]);
    try t.expectError(error.InvalidState, Attached.initContinuous(run, null, session));
    try run.pump();
}

const ContinuousOperationHold = struct {
    run: *f.Fixture,
    entered: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
    samples: [f.quantum * 2]f32 = undefined,
    failure: ?anyerror = null,
    fn hold(self: *ContinuousOperationHold) void {
        self.entered.store(true, .release);
        while (!self.release.load(.acquire)) std.Thread.yield() catch {};
    }
    fn renderHook(raw: *anyopaque, stage: rt.scheduler.GateStage) void {
        if (stage != .before_span) return;
        const self: *ContinuousOperationHold = @ptrCast(@alignCast(raw));
        self.hold();
    }
    fn controlHook(raw: *anyopaque) void {
        const self: *ContinuousOperationHold = @ptrCast(@alignCast(raw));
        self.hold();
    }
    fn renderMain(self: *ContinuousOperationHold) void {
        self.run.renderer.render(&self.samples, f.quantum, 2);
    }
    fn inspectControlMain(self: *ContinuousOperationHold, session: capture_control.Session) void {
        defer self.release.store(true, .release);
        self.inspectControl(session) catch |err| {
            self.failure = err;
        };
    }
    fn inspectControl(self: *ContinuousOperationHold, session: capture_control.Session) !void {
        try self.wait();
        try require(self.run.control.tick_v1.active.load(.acquire) != 0);
        inline for (.{ capture_control.Producer.frontier, capture_control.Producer.acceptance, capture_control.Producer.readiness }) |producer| try require(try capture_control.acknowledgement(session, producer) == null);
    }
    fn wait(self: *ContinuousOperationHold) !void {
        const begin = std.Io.Clock.awake.now(t.io);
        while (!self.entered.load(.acquire)) {
            if (begin.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 5 * std.time.ns_per_s) return error.InterleaveTimeout;
            std.Thread.yield() catch {};
        }
    }
};
test "readiness continuous failed capture acknowledges only after held real Render and Control operations end" {
    const run = try f.Fixture.create(.{});
    defer _ = run.finish() catch unreachable;
    var pin: capture_control.PinFailureAtomic = .{};
    const session = try pin.initExclusive(continuous_interval);
    var attached = try Attached.initContinuous(run, null, session);
    const evidence = try a.create(Evidence);
    defer a.destroy(evidence);
    evidence.* = .{};
    defer attached.close(run, evidence) catch unreachable;
    try capture_control.fail(session, .writer_failure);
    var rendering: ContinuousOperationHold = .{ .run = run };
    run.control.scheduled.test_hook = .{ .context = &rendering, .call = ContinuousOperationHold.renderHook };
    const renderer = try std.Thread.spawn(.{}, ContinuousOperationHold.renderMain, .{&rendering});
    var render_joined = false;
    defer {
        rendering.release.store(true, .release);
        if (!render_joined) renderer.join();
        run.control.scheduled.test_hook = null;
    }
    try rendering.wait();
    try require(run.renderer.callObservation().sequence & 1 != 0);
    try require(try capture_control.acknowledgement(session, .render) == null);
    rendering.release.store(true, .release);
    renderer.join();
    render_joined = true;
    run.control.scheduled.test_hook = null;
    try require(try capture_control.acknowledgement(session, .render) != null and run.renderer.renderFrame() == f.prelude_frames + f.quantum);
    var controlling: ContinuousOperationHold = .{ .run = run };
    run.control.test_before_collection_hook = .{ .context = &controlling, .call = ContinuousOperationHold.controlHook };
    // MusicRuntime Control remains on its owning thread. Only the inspector
    // moves to another thread while the real owner is held in its hook.
    const controller = try std.Thread.spawn(.{}, ContinuousOperationHold.inspectControlMain, .{ &controlling, session });
    var control_joined = false;
    defer {
        controlling.release.store(true, .release);
        if (!control_joined) controller.join();
        run.control.test_before_collection_hook = null;
    }
    try run.pump();
    controller.join();
    control_joined = true;
    run.control.test_before_collection_hook = null;
    if (controlling.failure) |err| return err;
    inline for (.{ capture_control.Producer.frontier, capture_control.Producer.acceptance, capture_control.Producer.readiness }) |producer| try require(try capture_control.acknowledgement(session, producer) != null);
    try require(run.control.tick_v1.active.load(.acquire) == 0 and run.service.readiness_supply_sink == null and run.service.readiness_lifecycle_sink == null and run.control.scheduled.control_sink == null);
}

test "readiness RCF3 fixed dependency and query capacities fail before cursor mutation and stay incomplete" {
    const validation = try a.create(ContinuousValidation);
    defer a.destroy(validation);
    validation.* = .{};
    // This is the private dependency queue arithmetic, not fabricated runtime
    // evidence. All 64 cells are addressable; a 65th has no writable index.
    for (0..sw.slot_capacity) |i| {
        try t.expectEqual(i, try validation.acceptanceIndex(i + 1));
        validation.sequences[1] += 1;
    }
    const sequences = validation.sequences;
    const read_cursor = validation.acceptance_read;
    try t.expectError(error.InvalidEvidence, validation.acceptanceIndex(sw.slot_capacity + 1));
    try t.expectEqualDeep(sequences, validation.sequences);
    try t.expectEqual(read_cursor, validation.acceptance_read);
    validation.acceptance_read = 1;
    try t.expectEqual(@as(usize, 0), try validation.acceptanceIndex(sw.slot_capacity + 1));
    var measurements: ContinuousMeasurements = .{};
    for (0..w.queries_per_tick) |i| try measurements.push(.{ .key = .{ .interval_id = continuous_interval, .tick_serial = 1, .attempt_ordinal = i + 1 }, .measurement = .{ .frames_per_second = 1, .version = 1 } });
    const pushed = measurements.pushed;
    const consumed = measurements.consumed;
    try t.expectError(error.InvalidEvidence, measurements.push(.{ .key = .{ .interval_id = continuous_interval, .tick_serial = 2, .attempt_ordinal = 1 }, .measurement = .{ .frames_per_second = 1, .version = 1 } }));
    try require(measurements.failed and measurements.pushed == pushed and measurements.consumed == consumed);
    try t.expectError(error.IncompleteTrace, ContinuousMeasurements.select(&measurements, measurements.facts[0].key));
    var counter: ContinuousMeasurements = .{ .pushed = std.math.maxInt(u64), .consumed = std.math.maxInt(u64) };
    try t.expectError(error.InvalidEvidence, counter.push(.{ .key = .{ .interval_id = continuous_interval, .tick_serial = 1, .attempt_ordinal = 1 }, .measurement = .{ .frames_per_second = 1, .version = 1 } }));
    try require(counter.failed and counter.pushed == std.math.maxInt(u64));
    // Observer-adapter-only failure: no engine action is called by this unit.
    // The separate real-writer test establishes continued audio and cleanup.
    validation.records = continuous_record_limit;
    var pin: capture_control.PinFailureAtomic = .{};
    const session = try pin.initExclusive(continuous_interval);
    var recorder: ContinuousRecorder = .{ .run = undefined, .session = session, .attached = null, .validation = validation, .spool = null };
    try recorder.record(.{ .end = {} });
    try require(recorder.recording_error != null);
    try t.expectEqual(@as(anyerror, error.InvalidEvidence), recorder.recording_error.?);
    try require(try capture_control.failure(session) == .dependency_budget);
    try recorder.record(.{ .end = {} });
    try require(validation.records == continuous_record_limit and try capture_control.failure(session) == .dependency_budget);
}

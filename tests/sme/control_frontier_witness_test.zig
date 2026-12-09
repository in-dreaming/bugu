//! Bounded Control-frontier evidence beside actual Render quantum evidence.
//! The public integrated V1 owner still performs all collection, acceptance,
//! planning, scheduling and DSP. No observed value is injected into that path.
//! These tests establish this narrow observer's noninterference, not recording,
//! full concurrent causality, replay or physical-device qualification.
const std = @import("std");
const audio = @import("bugu_audio");
const runtime = audio.runtime;
const music = audio.music;
const witness = runtime.control_frontier_witness;
const render_witness = @import("sme-render-witness");
const source = @import("sme-early-bank-fixture");
const t = std.testing;
const a = t.allocator;
const quantum: u32 = 256;
const lead: u64 = runtime.scheduler.default_profile.min_plan_lead_frames + runtime.scheduler.default_profile.late_race_budget_frames;

const Cleanup = struct { sample_leases: u64, live_instances: u64, active_voices: usize };
const Fixture = struct {
    control: *runtime.ControlRuntime,
    renderer: *runtime.RuntimeRenderer,
    owner: *music.MusicRuntime,
    adapter: audio.device.RuntimeFixedQuantumAdapter,
    bank: music.MusicBankRefV1,

    fn create(bytes: []const u8) !*Fixture {
        const self = try a.create(Fixture);
        errdefer a.destroy(self);
        self.control = try runtime.ControlRuntime.create(a);
        errdefer a.destroy(self.control);
        self.renderer = try a.create(runtime.RuntimeRenderer);
        errdefer a.destroy(self.renderer);
        self.renderer.initInPlace(self.control, 48_000);
        self.owner = try music.MusicRuntime.createV1(a, self.control, self.renderer, .{ .control_driver = .integrated, .quantum_frames = quantum, .seed = 26 });
        try self.adapter.initInPlace(self.renderer, quantum, 2);
        const ticket = try self.owner.loadBank(bytes);
        try t.expectEqual(.pending, try self.owner.pollLoad(ticket));
        try t.expect(try self.owner.workerOneV1());
        const loaded = try self.owner.pollLoad(ticket);
        try t.expect(loaded == .ready);
        self.bank = loaded.ready.bank;
        try self.owner.acknowledgeLoad(ticket);
        return self;
    }

    fn pump(self: *Fixture) !usize {
        return self.control.controlTickV1(runtime.max_control_drain);
    }

    fn finish(self: *Fixture) !Cleanup {
        self.control.test_control_frontier_hook = null;
        self.owner.test_tick_hook = null;
        try self.owner.shutdown();
        for (0..10) |_| _ = try self.pump();
        var output: [512 * 2]f32 = undefined;
        try self.adapter.renderChecked(&output, 512);
        for (0..2) |_| _ = try self.pump();
        const voices = self.renderer.activeVoiceCount();
        const report = try self.owner.destroyQuiescent();
        const result: Cleanup = .{ .sample_leases = report.sample_leases, .live_instances = report.live_instances, .active_voices = voices };
        try t.expectEqualDeep(Cleanup{ .sample_leases = 0, .live_instances = 0, .active_voices = 0 }, result);
        a.destroy(self.renderer);
        a.destroy(self.control);
        a.destroy(self);
        return result;
    }
};

fn closeAndDetach(run: *Fixture, bridge: *witness.Bridge, session: witness.Session) void {
    run.control.closeControlFrontierWitness(session) catch unreachable;
    while ((bridge.pop(session) catch unreachable) != null) {}
    run.control.detachControlFrontierWitness(session) catch unreachable;
}

fn drain(bridge: *witness.Bridge, session: witness.Session, storage: []witness.Event) ![]witness.Event {
    var count: usize = 0;
    while (try bridge.pop(session)) |event| {
        if (count == storage.len) return error.UnexpectedEvidenceCount;
        storage[count] = event;
        count += 1;
    }
    return storage[0..count];
}

fn attachRender(run: *Fixture, bridge: *render_witness.Bridge) !render_witness.Session {
    const token = try run.renderer.acquireDeviceQuiescence();
    defer run.renderer.releaseDeviceQuiescence(token) catch unreachable;
    return run.adapter.attachWitnessQuiescent(bridge, token);
}

fn closeAndDetachRender(run: *Fixture, bridge: *render_witness.Bridge, session: render_witness.Session) void {
    const token = run.renderer.acquireDeviceQuiescence() catch unreachable;
    defer run.renderer.releaseDeviceQuiescence(token) catch unreachable;
    run.adapter.closeWitnessQuiescent(token) catch unreachable;
    while ((bridge.pop(session) catch unreachable) != null) {}
    run.adapter.detachWitnessQuiescent(token) catch unreachable;
}

// Each spawned producer executes exactly one real callback and exits. Only
// Control-side seams join; no callback/Render hook waits, spins or sleeps.
const RenderStep = struct {
    run: *Fixture,
    output: []f32,
    thread: std.Thread.Id = 0,
    failure: ?anyerror = null,
    fn call(self: *RenderStep) void {
        self.thread = std.Thread.getCurrentId();
        self.run.adapter.renderChecked(self.output, quantum) catch |err| {
            self.failure = err;
        };
    }
};

const Interleave = struct {
    run: *Fixture,
    pcm: [quantum * 4]f32 = undefined,
    collection_frame: ?u64 = null,
    acceptance_frame: ?u64 = null,
    returned: [2]u64 = undefined,
    collected: usize = 0,
    planning: usize = 0,
    prepared: usize = 0,
    render_steps: usize = 0,
    failure: ?anyerror = null,

    fn advance(self: *Interleave) !void {
        if (self.render_steps >= 2) return error.ExcessRenderStep;
        var step: RenderStep = .{ .run = self.run, .output = self.pcm[self.render_steps * quantum * 2 ..][0 .. quantum * 2] };
        const thread = try std.Thread.spawn(.{}, RenderStep.call, .{&step});
        thread.join();
        if (step.failure) |err| return err;
        try t.expect(step.thread != std.Thread.getCurrentId());
        self.render_steps += 1;
    }
    fn observe(self: *Interleave, stage: runtime.ControlFrontierStage) !void {
        switch (stage) {
            .after_collect => {
                self.collected += 1;
                try t.expectEqual(@as(usize, 1), self.collected);
                try t.expectEqual(@as(usize, 0), self.planning);
                self.collection_frame = self.run.owner.control_frame;
                try self.advance();
            },
            .before_plan_horizon => {
                self.planning += 1;
                if (self.planning != 1) return;
                try t.expectEqual(@as(usize, 1), self.collected);
                try t.expectEqual(.prepare, self.run.control.tick_v1.phase);
                self.acceptance_frame = self.run.control.tick_v1.frame;
                try self.advance();
            },
        }
    }
    fn hook(raw: *anyopaque, stage: runtime.ControlFrontierStage) void {
        const self: *Interleave = @ptrCast(@alignCast(raw));
        if (self.failure != null) return;
        self.observe(stage) catch |err| {
            self.failure = err;
        };
    }
    fn queries(self: *Interleave) !void {
        self.prepared += 1;
        const scope = self.run.owner.tick_scope orelse return error.MissingTickScope;
        for (&self.returned) |*result| result.* = try scope.earliestPlanFrame();
    }
    fn tickHook(raw: *anyopaque, stage: music.MusicRuntime.TickStage) void {
        if (stage != .after_prepare) return;
        const self: *Interleave = @ptrCast(@alignCast(raw));
        self.queries() catch |err| {
            self.failure = err;
        };
    }
};

const Scenario = struct {
    pcm: [quantum * 8]f32,
    command: runtime.scheduler.CommandIdentity,
    block_id: u64,
    block_hash: [32]u8,
    returned: [2]u64,
    accepted: music.MusicRuntimeReceiptV1,
    terminal: music.MusicRuntimeReceiptV1,
    published_commands: usize,
    cleanup: Cleanup,
};

fn interleaved(bytes: []const u8, observed: bool) !Scenario {
    const run = try Fixture.create(bytes);
    var finished = false;
    defer if (!finished) {
        _ = run.finish() catch unreachable;
    };
    var bridge: witness.Bridge = .{};
    const session: ?witness.Session = if (observed) try run.control.attachControlFrontierWitness(&bridge, 731) else null;
    var attached = observed;
    defer if (attached) closeAndDetach(run, &bridge, session.?);
    var render_bridge: render_witness.Bridge = .{};
    const render_session: ?render_witness.Session = if (observed) try attachRender(run, &render_bridge) else null;
    var render_attached = observed;
    defer if (render_attached) closeAndDetachRender(run, &render_bridge, render_session.?);
    try t.expectEqual(.disabled, run.owner.public_recording.phase);
    const origin = run.renderer.renderFrame();
    var probe: Interleave = .{ .run = run };
    run.control.test_control_frontier_hook = .{ .context = &probe, .call = Interleave.hook };
    run.owner.test_tick_hook = .{ .context = &probe, .call = Interleave.tickHook };
    const request = try run.owner.start(run.bank, source.state_calm);
    const published = try run.pump();
    run.control.test_control_frontier_hook = null;
    run.owner.test_tick_hook = null;
    if (probe.failure) |err| return err;
    try t.expectEqual(@as(usize, 2), probe.render_steps);
    try t.expectEqual(@as(usize, 1), probe.prepared);
    try t.expect(probe.planning >= 3); // Actual owner query plus two TickV1 calls.
    try t.expectEqual(origin, probe.collection_frame.?);
    try t.expectEqual(origin + quantum, probe.acceptance_frame.?);
    try t.expectEqual(origin + 2 * quantum, run.renderer.renderFrame());
    for (probe.returned) |value| try t.expectEqual(origin + 2 * quantum + lead, value);
    const pending = run.owner.pending orelse return error.RealPlanNotPrepared;
    const block = &run.control.scheduled.slots[pending.block.index].block;
    try t.expectEqual(@as(u16, 1), block.count);
    const command = block.commands[0];
    try t.expect(command.payload == .group_start);
    try t.expectEqual(origin + 2 * quantum + lead, command.identity.execute_frame);
    try t.expectEqual(command.identity.execute_frame, block.start_frame);
    try t.expectEqual(pending.token, command.identity.token);
    const accepted = (try run.owner.pollReceiptV1()) orelse return error.MissingAcceptance;
    try t.expectEqual(request, accepted.ticket);
    try t.expect(accepted.event == .accepted);
    try t.expectEqual(origin + quantum, accepted.event.accepted.render_frame);
    var result: Scenario = undefined;
    result.command = command.identity;
    result.block_id = block.id;
    result.block_hash = block.content_hash;
    result.returned = probe.returned;
    result.accepted = accepted;
    result.published_commands = published;
    @memcpy(result.pcm[0 .. quantum * 4], &probe.pcm);

    if (session) |active| {
        var storage: [witness.slot_capacity]witness.Event = undefined;
        const events = try drain(&bridge, active, &storage);
        try t.expectEqual(probe.planning + 4, events.len);
        try t.expectEqual(witness.Kind.tick_open, events[0].kind);
        try t.expectEqual(witness.Kind.collect_frame, events[1].kind);
        try t.expectEqual(origin, events[1].frame);
        try t.expectEqual(witness.Kind.accept_frame, events[2].kind);
        try t.expectEqual(origin + quantum, events[2].frame);
        var ordinal: u64 = 0;
        for (events, 0..) |event, i| {
            try t.expectEqual(@as(u64, i + 1), event.sequence);
            try t.expectEqual(active.incarnation, event.incarnation);
            try t.expectEqual(active.generation, event.generation);
            try t.expectEqual(active.owner_identity, event.owner_identity);
            try t.expectEqual(active.interval_id, event.interval_id);
            try t.expectEqual(events[0].tick_serial, event.tick_serial);
            try t.expectEqual(run.control.stream_control_tick, event.control_tick);
            if (event.kind == .plan_query) {
                ordinal += 1;
                try t.expectEqual(ordinal, event.query_ordinal);
                try t.expectEqual(.prepare, event.phase);
                try t.expectEqual(origin + 2 * quantum, event.horizon);
                try t.expectEqual(@as(u64, runtime.scheduler.default_profile.min_plan_lead_frames), event.min_plan_lead_frames);
                try t.expectEqual(@as(u64, runtime.scheduler.default_profile.late_race_budget_frames), event.late_race_budget_frames);
                try t.expectEqual(.frame, event.plan_result);
                try t.expectEqual(event.horizon + lead, event.frame);
            }
        }
        try t.expectEqual(@as(u64, probe.planning), ordinal);
        const closing = events[events.len - 1];
        try t.expectEqual(witness.Kind.tick_close, closing.kind);
        try t.expectEqual(.success, closing.outcome);
        try t.expectEqual(@as(u32, 0), closing.error_code);
        // A tick-wide frame cannot equal this genuine F/F+Q/F+2Q triplet.
        try t.expect(events[1].frame < events[2].frame and events[2].frame < events[3].horizon);
        var generated: u64 = 0;
        var render_events: u64 = 0;
        while (try render_bridge.pop(render_session.?)) |event| {
            render_events += 1;
            try t.expectEqual(render_events, event.sequence); // Independent authority.
            if (event.kind == .quantum_complete) {
                generated += 1;
                try t.expectEqual(origin + generated * quantum, event.observation.render_frame);
            }
        }
        try t.expectEqual(@as(u64, 8), render_events);
        try t.expectEqual(@as(u64, 2), generated);
        try run.control.closeControlFrontierWitness(active);
        const terminal = (try bridge.terminal(active)).?;
        try t.expect(!terminal.incomplete);
        try t.expectEqual(@as(u64, events.len), terminal.events_attempted);
        try t.expectEqual(terminal.events_attempted, terminal.events_published);
        try t.expectEqual(@as(u64, 0), terminal.dropped_events);
        try run.control.detachControlFrontierWitness(active);
        attached = false;
        closeAndDetachRender(run, &render_bridge, render_session.?);
        render_attached = false;
    }
    // Real DSP crosses the prepared floor, then real Control acquires the
    // scheduler terminal and publishes the public executed phase receipt.
    try run.adapter.renderChecked(result.pcm[quantum * 4 ..], 2 * quantum);
    _ = try run.pump();
    const terminal = (try run.owner.pollReceiptV1()) orelse return error.MissingExecution;
    try t.expectEqual(request, terminal.ticket);
    try t.expect(terminal.event == .terminal and terminal.event.terminal == .executed);
    try t.expectEqual(result.command.execute_frame, terminal.event.terminal.executed.effective_frame);
    try t.expectEqual(.executed, terminal.event.terminal.executed.outcome);
    try t.expectEqual(@as(usize, 2), run.renderer.activeVoiceCount());
    try t.expect((try run.owner.pollReceiptV1()) == null);
    var audible = false;
    for (result.pcm) |sample| audible = audible or @abs(sample) > 0.001;
    try t.expect(audible);
    result.terminal = terminal;
    result.cleanup = try run.finish();
    finished = true;
    return result;
}

test "Control frontier real public V1 tick observes F then F+Q then F+2Q without changing plans PCM receipts or cleanup" {
    const bytes = try source.build(a);
    defer a.free(bytes);
    const plain = try interleaved(bytes, false);
    const observed = try interleaved(bytes, true);
    try t.expectEqualDeep(plain, observed);
}

fn start(run: *Fixture) !void {
    _ = try run.owner.start(run.bank, source.state_calm);
    _ = try run.pump();
    var output: [quantum * 2]f32 = undefined;
    try run.adapter.renderChecked(&output, quantum);
    _ = try run.pump();
    while (try run.owner.pollReceiptV1() != null) {}
    try t.expectEqual(@as(usize, 2), run.renderer.activeVoiceCount());
}

fn sameQuantum(actual: *Fixture, plain: *Fixture) !void {
    try t.expectEqual(try plain.pump(), try actual.pump());
    var expected: [quantum * 2]f32 = undefined;
    var observed: [quantum * 2]f32 = undefined;
    try plain.adapter.renderChecked(&expected, quantum);
    try actual.adapter.renderChecked(&observed, quantum);
    try t.expectEqualSlices(f32, &expected, &observed);
    try t.expectEqual(plain.renderer.renderFrame(), actual.renderer.renderFrame());
    try t.expectEqualDeep(plain.adapter.accounting(), actual.adapter.accounting());
    try t.expectEqual(plain.control.telemetry().live_instances, actual.control.telemetry().live_instances);
}

test "Control frontier full queue and lag expose missing attempts while actual engine keeps rendering unchanged" {
    const bytes = try source.build(a);
    defer a.free(bytes);
    const actual = try Fixture.create(bytes);
    defer {
        _ = actual.finish() catch unreachable;
    }
    const plain = try Fixture.create(bytes);
    defer {
        _ = plain.finish() catch unreachable;
    }
    try start(actual);
    try start(plain);
    var bridge: witness.Bridge = .{};
    const session = try actual.control.attachControlFrontierWitness(&bridge, 732);
    defer closeAndDetach(actual, &bridge, session);
    const origin = actual.renderer.renderFrame();
    // Four observations on each idle integrated tick. Do not drain the finite
    // host queue while real public playback and Control publication advance.
    for (0..witness.slot_capacity / 4 + 2) |_| try sameQuantum(actual, plain);
    const full = try bridge.status(session);
    try t.expectEqual(.queue_full, full.failure);
    try t.expectEqual(@as(u64, witness.slot_capacity), full.events_published);
    try t.expectEqual(@as(u64, 0), full.events_consumed);
    try t.expect(full.events_attempted > full.events_published);
    try t.expectEqual(full.events_attempted - full.events_published, full.dropped_events);
    try t.expect(actual.renderer.renderFrame() > origin);
    var storage: [witness.slot_capacity]witness.Event = undefined;
    const prefix = try drain(&bridge, session, &storage);
    try t.expectEqual(witness.slot_capacity, prefix.len);
    for (prefix, 0..) |event, i| try t.expectEqual(@as(u64, i + 1), event.sequence);
    const copied = prefix[0]; // Returned owned data survives slot reuse.
    const prior_last = prefix[prefix.len - 1].sequence;
    try sameQuantum(actual, plain);
    const resumed = try drain(&bridge, session, &storage);
    try t.expect(resumed.len > 0);
    try t.expectEqual(full.events_attempted + 1, resumed[0].sequence);
    try t.expect(resumed[0].sequence > prior_last + 1);
    try t.expectEqual(@as(u64, 1), copied.sequence);
    try t.expectEqual(.queue_full, (try bridge.status(session)).failure);
    try bridge.requestStop(session);
    try t.expect(try bridge.terminal(session) == null);
    try actual.control.closeControlFrontierWitness(session); // No future tick needed.
    const terminal = (try bridge.terminal(session)).?;
    try t.expect(terminal.incomplete);
    try t.expectEqual(.queue_full, terminal.failure);
    try t.expectEqual(terminal.events_attempted, terminal.events_published + terminal.dropped_events);
    try t.expectEqual(full.dropped_events, terminal.dropped_events);
    for (0..2) |_| try sameQuantum(actual, plain);
    try t.expectEqualDeep(terminal, (try bridge.terminal(session)).?);
    try t.expect(try bridge.pop(session) == null);
    try t.expectEqual(.disabled, actual.owner.public_recording.phase);
}

const StopInTick = struct {
    run: *Fixture,
    bridge: *witness.Bridge,
    session: witness.Session,
    cancel: bool,
    called: bool = false,
    failure: ?anyerror = null,
    fn check(self: *StopInTick) !void {
        self.called = true;
        if (self.cancel) try self.bridge.requestCancel(self.session) else try self.bridge.requestStop(self.session);
        try t.expect(try self.bridge.terminal(self.session) == null);
        try t.expectError(error.ConcurrentControl, self.run.control.closeControlFrontierWitness(self.session));
        try t.expectError(error.ConcurrentControl, self.run.control.detachControlFrontierWitness(self.session));
    }
    fn hook(raw: *anyopaque, stage: runtime.ControlFrontierStage) void {
        if (stage != .after_collect) return;
        const self: *StopInTick = @ptrCast(@alignCast(raw));
        self.check() catch |err| {
            self.failure = err;
        };
    }
};

test "Control frontier stop inside a real tick acknowledges that tick boundary without requiring another tick" {
    const bytes = try source.build(a);
    defer a.free(bytes);
    for ([_]bool{ false, true }) |cancel| {
        const run = try Fixture.create(bytes);
        defer {
            _ = run.finish() catch unreachable;
        }
        var bridge: witness.Bridge = .{};
        const session = try run.control.attachControlFrontierWitness(&bridge, 733);
        defer closeAndDetach(run, &bridge, session);
        var probe: StopInTick = .{ .run = run, .bridge = &bridge, .session = session, .cancel = cancel };
        run.control.test_control_frontier_hook = .{ .context = &probe, .call = StopInTick.hook };
        defer run.control.test_control_frontier_hook = null;
        _ = try run.owner.start(run.bank, source.state_calm);
        _ = try run.pump();
        run.control.test_control_frontier_hook = null;
        if (probe.failure) |err| return err;
        try t.expect(probe.called);
        const terminal = (try bridge.terminal(session)) orelse return error.TickBoundaryDidNotAcknowledgeStop;
        try t.expectEqual(cancel, terminal.incomplete);
        try t.expectEqual(if (cancel) witness.Failure.cancelled else witness.Failure.none, terminal.failure);
        try t.expectEqual(terminal.events_attempted, terminal.events_published);
        var storage: [witness.slot_capacity]witness.Event = undefined;
        const events = try drain(&bridge, session, &storage);
        try t.expectEqual(witness.Kind.tick_close, events[events.len - 1].kind);
        try t.expectEqual(.success, events[events.len - 1].outcome);
        try t.expectEqual(@as(u64, events.len), terminal.events_published);
        // Already terminal evidence is immutable even though the scheduled
        // start subsequently executes and public Control ticks continue.
        var output: [quantum * 2]f32 = undefined;
        try run.adapter.renderChecked(&output, quantum);
        _ = try run.pump();
        try t.expectEqual(@as(usize, 2), run.renderer.activeVoiceCount());
        try t.expectEqualDeep(terminal, (try bridge.terminal(session)).?);
        try t.expect(try bridge.pop(session) == null);
    }
}

test "Control frontier failed tick records partial real work and closure without changing the engine error" {
    const bytes = try source.build(a);
    defer a.free(bytes);
    const run = try Fixture.create(bytes);
    defer {
        _ = run.finish() catch unreachable;
    }
    var bridge: witness.Bridge = .{};
    const session = try run.control.attachControlFrontierWitness(&bridge, 734);
    defer closeAndDetach(run, &bridge, session);
    const lease = try run.owner.acquireSound(@enumFromInt(run.bank.asset_generation), source.sound_sfx);
    const instance = try run.control.reserveInstance();
    try run.control.submitPlay(.{ .instance = instance, .owner = lease.owner, .params = .{ .loop = true, .bus = .sfx, .gain = 0.25, .lowpass_hz = 24_000, .pan = -1 } });
    lease.release();
    const request = try run.owner.start(run.bank, source.state_calm);
    const next_plan = run.owner.next_plan_id;
    run.owner.next_plan_id = std.math.maxInt(u64);
    const result = run.pump();
    run.owner.next_plan_id = next_plan;
    try t.expectError(error.Overflow, result);
    try t.expect(!run.control.control_active.load(.acquire));
    try t.expectEqual(.idle, run.control.tick_v1.phase);
    var storage: [witness.slot_capacity]witness.Event = undefined;
    const events = try drain(&bridge, session, &storage);
    try t.expect(events.len >= 4);
    try t.expectEqual(witness.Kind.collect_frame, events[1].kind);
    try t.expectEqual(witness.Kind.accept_frame, events[2].kind);
    const failed = events[events.len - 1];
    try t.expectEqual(witness.Kind.tick_close, failed.kind);
    try t.expectEqual(.failed, failed.outcome);
    try t.expectEqual(@as(u32, @intFromError(error.Overflow)), failed.error_code);
    try t.expectEqual(.publish, failed.exit_phase);
    const accepted = (try run.owner.pollReceiptV1()).?;
    const rejected = (try run.owner.pollReceiptV1()).?;
    try t.expectEqual(request, accepted.ticket);
    try t.expect(accepted.event == .accepted);
    try t.expectEqual(request, rejected.ticket);
    try t.expectEqual(.resource_limit, rejected.event.terminal.rejected);
    try t.expect(run.owner.pending == null);
    // SFX drained before the music error still reaches actual DSP.
    var output: [quantum * 2]f32 = undefined;
    try run.adapter.renderChecked(&output, quantum);
    try t.expectEqual(@as(usize, 1), run.renderer.activeVoiceCount());
    var audible = false;
    for (output) |sample| audible = audible or @abs(sample) > 0.001;
    try t.expect(audible);
    try run.control.closeControlFrontierWitness(session);
    const terminal = (try bridge.terminal(session)).?;
    // The observed error itself is complete evidence, not event loss.
    try t.expect(!terminal.incomplete);
    try t.expectEqual(.none, terminal.failure);
    try t.expectEqual(@as(u64, events.len), terminal.events_published);
}

const QueryOverflow = struct {
    run: *Fixture,
    queried: bool = false,
    failure: ?anyerror = null,
    fn check(self: *QueryOverflow) !void {
        self.queried = true;
        const scope = self.run.owner.tick_scope orelse return error.MissingTickScope;
        const saved = self.run.control.scheduled.commit_horizon.load(.acquire);
        // An isolated error-path probe, with Render stopped and the original
        // frontier restored before leaving this Control seam. This sentinel is
        // not used by the genuine interleaving/PCM oracle above.
        self.run.control.scheduled.commit_horizon.store(std.math.maxInt(u64), .release);
        defer self.run.control.scheduled.commit_horizon.store(saved, .release);
        try t.expectError(error.UnsafeFrameRange, scope.earliestPlanFrame());
    }
    fn hook(raw: *anyopaque, stage: music.MusicRuntime.TickStage) void {
        if (stage != .after_prepare) return;
        const self: *QueryOverflow = @ptrCast(@alignCast(raw));
        self.check() catch |err| {
            self.failure = err;
        };
    }
};

test "Control frontier observes exact planning overflow and excludes queries outside admitted integrated ticks" {
    const bytes = try source.build(a);
    defer a.free(bytes);
    const run = try Fixture.create(bytes);
    defer {
        _ = run.finish() catch unreachable;
    }
    var bridge: witness.Bridge = .{};
    const session = try run.control.attachControlFrontierWitness(&bridge, 735);
    defer closeAndDetach(run, &bridge, session);
    _ = try run.control.earliestPlanFrame();
    try t.expectEqual(@as(u64, 0), (try bridge.status(session)).events_attempted);
    var probe: QueryOverflow = .{ .run = run };
    run.owner.test_tick_hook = .{ .context = &probe, .call = QueryOverflow.hook };
    defer run.owner.test_tick_hook = null;
    _ = try run.pump();
    run.owner.test_tick_hook = null;
    if (probe.failure) |err| return err;
    try t.expect(probe.queried);
    var storage: [witness.slot_capacity]witness.Event = undefined;
    const events = try drain(&bridge, session, &storage);
    var queries: usize = 0;
    for (events) |event| if (event.kind == .plan_query) {
        queries += 1;
        try t.expectEqual(@as(u64, 1), event.query_ordinal);
        try t.expectEqual(.prepare, event.phase);
        try t.expectEqual(std.math.maxInt(u64), event.horizon);
        try t.expectEqual(.unsafe_frame_range, event.plan_result);
        try t.expectEqual(@as(u32, @intFromError(error.UnsafeFrameRange)), event.error_code);
    };
    try t.expectEqual(@as(usize, 1), queries);
    try t.expectEqual(.success, events[events.len - 1].outcome);
    const attempted = (try bridge.status(session)).events_attempted;
    _ = try run.control.earliestPlanFrame();
    try t.expectEqual(attempted, (try bridge.status(session)).events_attempted);
}

test "Control frontier idle close drained reuse and stale session rejection preserve terminal identity" {
    const bytes = try source.build(a);
    defer a.free(bytes);
    const run = try Fixture.create(bytes);
    defer {
        _ = run.finish() catch unreachable;
    }
    var bridge: witness.Bridge = .{};
    const first = try run.control.attachControlFrontierWitness(&bridge, 736);
    var attached = true;
    var active = first;
    defer if (attached) closeAndDetach(run, &bridge, active);
    _ = try run.pump();
    try bridge.requestStop(first);
    try t.expect(try bridge.terminal(first) == null); // Request is not closure.
    try t.expectError(error.InvalidState, run.control.detachControlFrontierWitness(first));
    try run.control.closeControlFrontierWitness(first);
    const closed = (try bridge.terminal(first)).?;
    try t.expect(!closed.incomplete);
    try t.expectEqual(first.incarnation, closed.incarnation);
    try t.expectEqual(first.generation, closed.generation);
    try t.expectEqual(first.owner_identity, closed.owner_identity);
    try t.expectEqual(first.interval_id, closed.interval_id);
    try t.expectError(error.Undrained, run.control.detachControlFrontierWitness(first));
    var storage: [witness.slot_capacity]witness.Event = undefined;
    const retained = try drain(&bridge, first, &storage);
    try t.expectEqual(@as(u64, retained.len), closed.events_published);
    try t.expectEqualDeep(closed, (try bridge.terminal(first)).?);
    try run.control.detachControlFrontierWitness(first);
    attached = false;
    const second = try run.control.attachControlFrontierWitness(&bridge, 737);
    active = second;
    attached = true;
    try t.expectEqual(first.incarnation, second.incarnation);
    try t.expectEqual(first.generation + 1, second.generation);
    try t.expectEqual(first.owner_identity, second.owner_identity);
    try t.expectEqual(@as(u64, 737), second.interval_id);
    try t.expectError(error.StaleSession, bridge.pop(first));
    try t.expectError(error.StaleSession, bridge.status(first));
    try t.expectError(error.StaleSession, bridge.terminal(first));
    try t.expectError(error.StaleSession, bridge.requestStop(first));
    try t.expectError(error.StaleSession, run.control.closeControlFrontierWitness(first));
    try t.expectError(error.StaleSession, run.control.detachControlFrontierWitness(first));
    try t.expectEqual(@as(u64, 0), (try bridge.status(second)).events_attempted);
    try run.control.closeControlFrontierWitness(second); // Even an empty interval closes.
    try t.expectEqual(@as(u64, 0), (try bridge.terminal(second)).?.events_published);
    try run.control.detachControlFrontierWitness(second);
    attached = false;
    bridge = .{}; // Same storage address, reconstructed observer incarnation.
    const third = try run.control.attachControlFrontierWitness(&bridge, 738);
    active = third;
    attached = true;
    try t.expect(third.incarnation != first.incarnation);
    try t.expectError(error.StaleSession, bridge.terminal(second));
    try t.expectEqual(@as(u64, 0), (try bridge.status(third)).events_attempted);
}

test "Control frontier bounded storage and unpublished attempts cannot masquerade as a complete terminal" {
    try t.expectEqual(@sizeOf(witness.Event), witness.event_bytes);
    try t.expectEqual(witness.slot_capacity * @sizeOf(witness.Event), witness.slot_storage_bytes);
    try t.expectEqual(@sizeOf(witness.Bridge), witness.bridge_bytes);
    try t.expect(witness.bridge_bytes >= witness.slot_storage_bytes);
    var owner: u8 = 0;
    var bridge: witness.Bridge = .{};
    const session = try bridge.attachAtBoundary(&owner, try witness.allocateOwnerIdentity(), 739);
    const Probe = struct {
        session: witness.Session,
        checked: usize = 0,
        failure: ?anyerror = null,
        fn check(self: *@This(), producer: *witness.Bridge, event: witness.Event) !void {
            try t.expectEqual(@as(u64, self.checked + 1), event.sequence);
            try t.expect(try producer.pop(self.session) == null);
            try t.expect(try producer.terminal(self.session) == null);
            const status = try producer.status(self.session);
            try t.expectEqual(event.sequence, status.events_attempted);
            try t.expectEqual(event.sequence - 1, status.events_published);
            self.checked += 1;
        }
        fn hook(raw: *anyopaque, producer: *witness.Bridge, event: witness.Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.check(producer, event) catch |err| {
                self.failure = err;
            };
        }
    };
    var probe: Probe = .{ .session = session };
    bridge.test_before_publish_hook = .{ .context = &probe, .call = Probe.hook };
    bridge.beginTick(session, 1, 1);
    const opened = (try bridge.pop(session)).?;
    try t.expectEqual(.tick_open, opened.kind);
    try bridge.requestStop(session);
    bridge.endTick(session, 1, .publish, null);
    bridge.test_before_publish_hook = null;
    if (probe.failure) |err| return err;
    try t.expectEqual(@as(usize, 2), probe.checked);
    const closed = (try bridge.terminal(session)).?;
    try t.expect(!closed.incomplete);
    try t.expectEqual(@as(u64, 2), closed.events_attempted);
    try t.expectEqual(closed.events_attempted, closed.events_published);
    try t.expectEqual(closed.ticks_opened, closed.ticks_closed);
    try t.expectError(error.Undrained, bridge.detachAtBoundary(session, &owner));
    try t.expectEqual(.tick_close, (try bridge.pop(session)).?.kind);
    try bridge.detachAtBoundary(session, &owner);
}

test "Control frontier counter and query ordinal exhaustion fail evidence closed without wrapping" {
    for ([_]bool{ false, true }) |exhaust_ordinal| {
        var owner: u8 = 0;
        var bridge: witness.Bridge = .{};
        const session = try bridge.attachAtBoundary(&owner, try witness.allocateOwnerIdentity(), 740);
        bridge.beginTick(session, 1, 1);
        _ = try bridge.pop(session);
        if (exhaust_ordinal) {
            bridge.query_ordinal = std.math.maxInt(u64);
            bridge.observePlan(session, 1, .prepare, 50, 64, 64, 178);
            const query = (try bridge.pop(session)).?;
            try t.expectEqual(.plan_query, query.kind);
            try t.expectEqual(@as(u64, 0), query.query_ordinal);
        } else {
            bridge.events_attempted.store(std.math.maxInt(u64), .release);
            bridge.observeFrame(session, 1, .collect_frame, .collect, 50);
            try t.expect(try bridge.pop(session) == null);
        }
        try bridge.requestStop(session);
        bridge.endTick(session, 1, .publish, null);
        const terminal = (try bridge.terminal(session)).?;
        try t.expect(terminal.incomplete);
        try t.expectEqual(.counter_exhausted, terminal.failure);
        try t.expectEqual(terminal.ticks_opened, terminal.ticks_closed);
        if (exhaust_ordinal) {
            try t.expectEqual(std.math.maxInt(u64), terminal.last_query_ordinal);
            try t.expectEqual(@as(u64, 3), terminal.events_attempted);
        } else {
            try t.expectEqual(std.math.maxInt(u64), terminal.events_attempted);
            try t.expectEqual(@as(u64, 2), terminal.dropped_events);
            try t.expectEqual(@as(u64, 1), terminal.events_published);
        }
        while (try bridge.pop(session) != null) {}
        try bridge.detachAtBoundary(session, &owner);
    }
}

test "Control frontier bound owner and interval identities reject cross-owner and stale numeric aliases" {
    var first_owner: u8 = 0;
    var other_owner: u8 = 0;
    var bridge: witness.Bridge = .{};
    const first_id = try witness.allocateOwnerIdentity();
    const other_id = try witness.allocateOwnerIdentity();
    try t.expect(first_id != other_id);
    const first = try bridge.attachAtBoundary(&first_owner, first_id, 741);
    try t.expectError(error.InvalidState, bridge.closeAtBoundary(first, &other_owner));
    var forged = first;
    forged.owner_identity = other_id;
    try t.expectError(error.StaleSession, bridge.pop(forged));
    forged = first;
    forged.interval_id += 1;
    try t.expectError(error.StaleSession, bridge.status(forged));
    try bridge.closeAtBoundary(first, &first_owner);
    const copied_terminal = (try bridge.terminal(first)).?;
    try bridge.detachAtBoundary(first, &first_owner);
    const second = try bridge.attachAtBoundary(&other_owner, other_id, 742);
    try t.expectEqual(first.generation + 1, second.generation);
    try t.expectEqual(other_id, second.owner_identity);
    try t.expectError(error.StaleSession, bridge.terminal(first));
    try t.expectEqual(first_id, copied_terminal.owner_identity);
    try bridge.closeAtBoundary(second, &other_owner);
    try bridge.detachAtBoundary(second, &other_owner);
}

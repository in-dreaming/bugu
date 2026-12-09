//! Actual late destruction, with a real loaded owner, fixed Worker and Gate.
//! Includes one test-only joined Service borrow; production Host admission stays disabled.
//! Control is the test thread; bounded consumer probes are separately joined.
//! No device callback thread exists. Genuine DeviceQuiescence and the actual
//! Worker join bound the pinned adapter lifetime; no production Host is claimed.
const std = @import("std");
const f = @import("sme-stream-reload-fixture");
const source = @import("sme-author-preview-v1").source;
const finalization = @import("sme-live-finalization-driver");
const Driver = finalization.Driver;
const trace = @import("sme-trace");
const t = std.testing;
const a = t.allocator;
const Owner = f.music.MusicRuntime;
const Binding = finalization.Binding;
const Renderer = f.runtime.audio.RuntimeRenderer;

fn compiledBank() ![]u8 {
    const text = try std.mem.replaceOwned(u8, a, f.authored_source, "max_chunk_bytes=262144", "max_chunk_bytes=65536");
    defer a.free(text);
    return f.buildSource(.a, text, null);
}

const PoisonedEnd = struct {
    bytes: [0]u8 = .{},
    writer: std.Io.Writer = undefined,
    attempts: usize = 0,
    failures: usize = 0,
    worker_thread: ?std.Thread.Id = null,
    actual_worked: ?bool = null,
    fn init(self: *PoisonedEnd) !void {
        self.writer = .fixed(&self.bytes);
        // Real fixed-storage loss before the Worker call. This small probe is
        // callback isolation evidence, not a complete compact packet recorder.
        try t.expectError(error.WriteFailed, self.writer.writeByte(0));
    }
    fn emit(raw: *anyopaque, result: anyerror!bool) void {
        const self: *PoisonedEnd = @ptrCast(@alignCast(raw));
        self.attempts += 1;
        self.worker_thread = std.Thread.getCurrentId();
        const worked = result catch {
            self.failures += 1;
            return;
        };
        self.actual_worked = worked;
        // Still attempt the actual result despite earlier loss. The callback
        // cannot allocate, wait, perform I/O, or replace the engine return.
        self.writer.writeByte(@intFromBool(worked)) catch {
            self.failures += 1;
        };
    }
};

const Fixture = struct {
    const SealFault = Driver.SealFault;
    run: *f.runtime.Run,
    provider: *source.Provider,
    load_ticket: ?f.music.MusicLoadTicketV1 = null,
    driver: Driver = .{},
    token: ?Renderer.DeviceQuiescence = null,
    pending_count: usize = 0,
    close_failures: usize = 0,
    poisoned_end: PoisonedEnd = .{},

    fn create(bytes: []const u8, fault: source.Fault) !*Fixture {
        const self = try a.create(Fixture);
        errdefer a.destroy(self);
        const run = try f.runtime.Run.create(.{ .kind = .authoring, .control_driver = .integrated, .quantum_frames = 256 });
        errdefer run.finish() catch @panic("unstarted final-boundary owner retained custody");
        const provider = try source.Provider.create(a, bytes, fault);
        errdefer provider.destroy() catch @panic("unstarted provider retained custody");
        self.* = .{ .run = run, .provider = provider };
        try self.driver.init(run.owner);
        try self.driver.start();
        self.load(bytes) catch @panic("actual final-boundary load failed; pinned Worker custody retained");
        return self;
    }
    fn step(self: *Fixture) !bool {
        return self.driver.one(false);
    }
    fn park(self: *Fixture) !Binding.Park {
        return self.driver.park();
    }
    fn resumePending(self: *Fixture) !void {
        return self.driver.resumePending();
    }
    fn prepare(self: *Fixture) !Binding.Outcome {
        return self.driver.prepare(self.token.?);
    }
    fn finalize(self: *Fixture, capability: Binding.Capability) !Binding.Report {
        return self.driver.finalize(capability);
    }
    fn provePoisonedEnd(self: *Fixture) !void {
        try self.poisoned_end.init();
        const observer: Driver.EndObserver = .{ .context = &self.poisoned_end, .emit = PoisonedEnd.emit };
        try self.driver.attachEndObserver(observer);
        var attached = true;
        defer if (attached) self.driver.detachEndObserver(observer) catch @panic("Worker end observer custody retained");
        var copied = self.driver;
        try t.expectError(error.InvalidState, copied.one(false));
        try t.expectError(error.InvalidState, copied.detachEndObserver(observer));
        try t.expectError(error.InvalidState, copied.park());
        try t.expect(self.driver.end_observer != null);
        const token = try self.run.renderer.acquireDeviceQuiescence();
        defer self.run.renderer.releaseDeviceQuiescence(token) catch @panic("probe quiescence custody retained");
        try t.expectError(error.InvalidState, self.driver.prepare(token));
        try t.expect(self.driver.current_park == null and !self.run.owner.control_torn_down);
        const before = self.driver.end_attempts.load(.acquire);
        const worked = try self.step();
        try self.driver.detachEndObserver(observer);
        attached = false;
        try t.expectEqual(worked, self.poisoned_end.actual_worked.?);
        try t.expectEqual(@as(usize, 1), self.poisoned_end.attempts);
        try t.expectEqual(@as(usize, 1), self.poisoned_end.failures);
        try t.expectEqual(self.run.owner.worker_thread.?, self.poisoned_end.worker_thread.?);
        try t.expect(self.poisoned_end.worker_thread.? != std.Thread.getCurrentId());
        try t.expectEqual(before + 1, self.driver.end_attempts.load(.acquire));
        const parked = try self.park();
        try t.expect(self.driver.gate.parked(self.driver.gate.epoch, parked.sequence));
        try t.expectEqual(before + 1, self.driver.ack_end_attempts.load(.acquire));
        try self.resumePending();
        _ = try self.step(); // genuine progress before the next park request
    }
    fn load(self: *Fixture, bytes: []const u8) !void {
        const ticket = try self.run.owner.loadBankWithSources(bytes, self.provider.provider());
        self.load_ticket = ticket;
        try t.expect(try self.step());
        const result = try self.run.owner.pollLoad(ticket);
        try t.expect(result == .ready);
        self.run.bank = result.ready.bank;
        try self.run.owner.acknowledgeLoad(ticket);
        try t.expect(self.run.owner.owned_streaming != null and self.run.owner.generation != null);
        try t.expectEqual(@as(usize, f.resource_count), self.provider.counts.live);
    }
    fn shutdown(self: *Fixture) !void {
        if (self.token != null) return;
        try self.run.owner.shutdown();
        // No play was dispatched. A test may have queued an intent which real
        // shutdown rejects. Exercise ordinary collection and actual Render
        // before taking genuine no-callback/device exclusion custody.
        for (0..2) |_| try self.run.pump();
        const pcm = try self.run.render(256);
        defer a.free(pcm);
        for (0..2) |_| try self.run.pump();
        self.token = try self.run.renderer.acquireDeviceQuiescence();
    }
    fn boundary(self: *Fixture) !Binding.Capability {
        try self.shutdown();
        // Original per-source retirement closes at most the actual finite bank
        // source count. Extra iterations cover its claim and one close retry.
        for (0..f.resource_count + 4) |_| {
            const outcome = self.prepare() catch |err| {
                if (err != error.DrainPending) return err;
                self.pending_count += 1;
                if (self.driver.session.capability != null or self.driver.session.blocked()) return error.UnexpectedFinalCapability;
                try self.resumePending();
                _ = self.step() catch |worker_err| {
                    if (worker_err != error.SourceCloseFailed) return worker_err;
                    self.close_failures += 1;
                    continue;
                };
                continue;
            };
            return switch (outcome) {
                .ready_for_final_free => |capability| capability,
                .destroyed => error.UnexpectedEarlyFree,
            };
        }
        return error.FinalBoundaryDidNotFinish;
    }
    fn finish(self: *Fixture) !void {
        if (self.driver.owner_alive) {
            const capability = if (self.driver.session.capability) |value| value else try self.boundary();
            _ = try self.finalize(capability);
        }
        if (!self.driver.joined) try self.driver.joinAfterDestroyed();
        try t.expect(self.driver.worker_exited.load(.acquire));
        try t.expectEqual(.destroyed, self.driver.session.phase.load(.acquire));
        try self.run.renderer.releaseDeviceQuiescence(self.token.?);
        self.token = null;
        try t.expectEqual(self.provider.counts.opened, self.provider.counts.closed);
        try self.provider.destroy();
        a.destroy(self.run.renderer);
        a.destroy(self.run.control);
        a.destroy(self.run);
        a.destroy(self);
    }
};

// Exercise existing consumer-thread semantics using a real, joined thread.
// The phase guard must not silently add Control affinity to these APIs.
const ConsumerProbe = struct {
    owner: *Owner,
    blocked: bool,
    failure: ?anyerror = null,
    fn run(self: *ConsumerProbe) void {
        self.check() catch |err| {
            self.failure = err;
        };
    }
    fn check(self: *ConsumerProbe) !void {
        if (self.blocked) {
            try t.expectError(error.InvalidState, self.owner.pollReceiptV1());
            try t.expectError(error.InvalidState, self.owner.pollPhaseReceiptV1());
            try t.expectError(error.InvalidState, self.owner.snapshotV1());
            try t.expectError(error.InvalidState, self.owner.snapshot());
            try t.expect(self.owner.pollReceipt() == null);
        } else {
            try t.expect(try self.owner.pollReceiptV1() == null);
            try t.expect(try self.owner.pollPhaseReceiptV1() == null);
            _ = try self.owner.snapshotV1();
            _ = try self.owner.snapshot();
            try t.expect(self.owner.pollReceipt() == null);
        }
    }
    fn exercise(owner: *Owner, blocked: bool) !void {
        var probe: ConsumerProbe = .{ .owner = owner, .blocked = blocked };
        const thread = try std.Thread.spawn(.{}, run, .{&probe});
        thread.join();
        if (probe.failure) |err| return err;
    }
};

test "actual late boundary retains one owner capability only after real provider close retries" {
    const bytes = try compiledBank();
    defer a.free(bytes);
    const fixture = try Fixture.create(bytes, .{ .fail_close_call = 1 });
    defer fixture.finish() catch @panic("actual final-boundary cleanup retained custody");
    try fixture.provePoisonedEnd();
    try ConsumerProbe.exercise(fixture.run.owner, false);
    // A real queued request is rejected by the genuine shutdown path. Keep its
    // real terminal receipt unpolled to prove the closed consumer cannot pop it.
    const request = try fixture.run.owner.start(fixture.run.bank.?, f.state);
    try fixture.shutdown();
    const owner = fixture.run.owner;
    const service = owner.owned_streaming.?;
    const old_token = fixture.token.?;
    try fixture.run.renderer.releaseDeviceQuiescence(old_token);
    fixture.token = try fixture.run.renderer.acquireDeviceQuiescence();
    const park = try fixture.park();
    try t.expectError(error.InvalidState, Binding.prepare(owner, &fixture.driver.session, park, old_token));
    try t.expectEqual(@as(u64, 0), owner.test_finalization_nonce);
    var stale_park = park;
    stale_park.sequence += 1;
    try t.expectError(error.InvalidState, Binding.prepare(owner, &fixture.driver.session, stale_park, fixture.token.?));
    try t.expect(fixture.driver.session.capability == null and owner.generation != null);
    try t.expectError(error.DrainPending, fixture.prepare());
    fixture.pending_count += 1;
    try t.expect(fixture.driver.session.capability == null and fixture.provider.counts.live == f.resource_count);
    try fixture.resumePending();
    try t.expectError(error.SourceCloseFailed, fixture.step());
    fixture.close_failures += 1;
    fixture.driver.fail_late_validate_once = true;
    try t.expectError(error.TestLateValidation, fixture.boundary());
    try t.expect(fixture.driver.session.capability == null and owner.test_finalization_nonce == 0);
    try t.expect(owner.generation == null and owner.owned_streaming == service);
    try t.expect(owner.worker_streaming.load(.acquire) == service);
    try t.expect(!owner.control_guard.load(.acquire) and !owner.worker_guard.load(.acquire));
    // The failed late check is still pre-token: same Worker really resumes,
    // completes its normal Service call, then acknowledges a fresh park.
    try fixture.resumePending();
    _ = try fixture.step();
    const capability = try fixture.boundary();
    try t.expect(fixture.pending_count != 0 and fixture.close_failures == 1);
    try t.expectEqual(@as(usize, f.resource_count), fixture.provider.counts.closed);
    try t.expectEqual(@as(usize, f.resource_count + 1), fixture.provider.counts.close_attempts);
    try t.expect(owner.generation == null and owner.owned_streaming == service and owner.service_custody.?.service == service);
    try t.expect(owner.control_torn_down and owner.worker_streaming.load(.acquire) == null and owner.worker_generation.load(.acquire) == null);
    try t.expect(!owner.control_guard.load(.acquire) and !owner.worker_guard.load(.acquire));
    try t.expectEqual(@as(u64, 1), owner.test_finalization_nonce);
    const duplicate = try fixture.prepare();
    try t.expect(std.meta.eql(capability, duplicate.ready_for_final_free));
    try t.expectEqual(@as(u64, 1), owner.test_finalization_nonce);
    try t.expectError(error.InvalidState, owner.destroyQuiescent());
    const receipt_tail = owner.ingress.receipt_tail.load(.acquire);
    const receipt_head = owner.ingress.receipt_head.load(.acquire);
    const receipt_credits = owner.ingress.credits.load(.acquire);
    try t.expect(receipt_head != receipt_tail);
    try t.expectEqualDeep(request, owner.ingress.receipts[receipt_tail % owner.ingress.receipts.len].ticket);
    const phase_tail = owner.receipts.tail.load(.acquire);
    const input_count = owner.input_count;
    const schedule_count = owner.observation_count;
    var readers: [3]u32 = undefined;
    for (&owner.snapshots, 0..) |*slot, index| readers[index] = slot.readers.load(.acquire);
    try t.expectError(error.InvalidState, owner.pollReceiptV1());
    try t.expectError(error.InvalidState, owner.pollPhaseReceiptV1());
    try t.expectError(error.InvalidState, owner.snapshotV1());
    try t.expectError(error.InvalidState, owner.snapshot());
    try t.expect(owner.pollReceipt() == null);
    try ConsumerProbe.exercise(owner, true);
    try t.expectError(error.InvalidState, owner.pollLoad(fixture.load_ticket.?));
    try t.expectError(error.InvalidState, owner.acknowledgeLoad(fixture.load_ticket.?));
    var inputs: [0]trace.Input = .{};
    var schedule: [0]trace.ScheduleEntry = .{};
    try t.expectError(error.InvalidState, owner.copyAndDrainTraceWithProvenanceV1(&inputs, &schedule));
    try t.expectError(error.InvalidState, owner.drainStatusV1());
    try t.expectError(error.InvalidState, owner.submitV1(fixture.run.bank.?, .pause));
    try t.expectEqual(receipt_tail, owner.ingress.receipt_tail.load(.acquire));
    try t.expectEqual(receipt_head, owner.ingress.receipt_head.load(.acquire));
    try t.expectEqual(receipt_credits, owner.ingress.credits.load(.acquire));
    try t.expectEqual(phase_tail, owner.receipts.tail.load(.acquire));
    try t.expectEqual(@as(u32, 0), owner.context_raw_callers.load(.acquire));
    try t.expectEqual(input_count, owner.input_count);
    try t.expectEqual(schedule_count, owner.observation_count);
    for (&owner.snapshots, 0..) |*slot, index| try t.expectEqual(readers[index], slot.readers.load(.acquire));
    const worker_error_before = owner.worker_failure.load(.acquire);
    try t.expectError(error.InvalidState, owner.workerOneV1());
    try t.expectEqual(worker_error_before, owner.worker_failure.load(.acquire));
    try t.expectError(error.InvalidState, fixture.resumePending());
    try t.expect(!fixture.driver.gate.stopped.load(.acquire));

    // Mutations are copied caller values. They never overwrite owner, Gate,
    // leases, counters, actual token state, or the immutable issued capability.
    var wrong = capability;
    wrong.nonce += 1;
    try t.expectError(error.InvalidState, Binding.finalize(owner, wrong));
    wrong = capability;
    wrong.park.host.epoch += 1;
    try t.expectError(error.InvalidState, Binding.finalize(owner, wrong));
    wrong = capability;
    wrong.park.sequence += 1;
    try t.expectError(error.InvalidState, Binding.finalize(owner, wrong));
    wrong = capability;
    wrong.quiescence = old_token;
    try t.expectError(error.InvalidState, Binding.finalize(owner, wrong));
    var other_session: Binding.Session = .{};
    wrong = capability;
    wrong.session = &other_session;
    try t.expectError(error.InvalidState, Binding.finalize(owner, wrong));
    const other_run = try f.runtime.Run.create(.{ .kind = .authoring, .control_driver = .integrated, .quantum_frames = 256 });
    defer other_run.finish() catch @panic("foreign ordinary owner cleanup failed");
    wrong = capability;
    wrong.owner = other_run.owner;
    try t.expectError(error.InvalidState, Binding.finalize(owner, wrong));
    const other_service = try f.rt.streaming.Service.create(a, service.profile);
    defer other_service.destroy() catch @panic("foreign virgin Service cleanup failed");
    wrong = capability;
    wrong.service = other_service;
    try t.expectError(error.InvalidState, Binding.finalize(owner, wrong));
    try t.expectEqual(@as(usize, 0), fixture.driver.seal_attempts);
    try t.expectEqual(.issued, fixture.driver.session.phase.load(.acquire));

    const report = try fixture.finalize(capability);
    try t.expectEqual(@as(u64, 0), report.sample_leases);
    try t.expectEqual(@as(u64, 0), report.live_instances);
    try t.expectEqualDeep(report, fixture.driver.session.actual_report.?);
    try t.expect(fixture.driver.gate.stopped.load(.acquire) and !fixture.driver.joined);
    try t.expectError(error.InvalidState, fixture.driver.gate.resumeAfterPending(fixture.driver.gate.epoch, capability.park.sequence));
    try t.expectError(error.InvalidState, fixture.driver.gate.requestPark(fixture.driver.gate.epoch));
    try t.expectError(error.InvalidState, fixture.finalize(capability));
    try t.expectError(error.InvalidState, fixture.prepare());
    try fixture.driver.joinAfterDestroyed();
    try t.expectError(error.InvalidState, fixture.driver.start());
    try t.expectError(error.InvalidState, fixture.finalize(capability));
    try t.expectError(error.InvalidState, fixture.prepare());
    // No dereference of owner, service or copied capability pointer after free.
}

test "actual final seal errors before and after the stopped store retain exact retry custody" {
    const bytes = try compiledBank();
    defer a.free(bytes);
    inline for (.{ Fixture.SealFault.before_store, Fixture.SealFault.after_store }) |fault| {
        const fixture = try Fixture.create(bytes, .{});
        defer fixture.finish() catch @panic("actual failed-seal cleanup retained custody");
        const capability = try fixture.boundary();
        const owner = fixture.run.owner;
        const service = owner.owned_streaming.?;
        fixture.driver.seal_fault = fault;
        try t.expectError(if (fault == .before_store) error.TestBeforeSeal else error.TestAfterSeal, fixture.finalize(capability));
        try t.expectEqual(.sealing, fixture.driver.session.phase.load(.acquire));
        try t.expectEqual(fault == .after_store, fixture.driver.gate.stopped.load(.acquire));
        try t.expect(fixture.driver.owner_alive and owner.owned_streaming == service and owner.service_custody.?.service == service);
        try t.expect(owner.worker_streaming.load(.acquire) == null and owner.generation == null);
        try t.expect(!owner.control_guard.load(.acquire) and !owner.worker_guard.load(.acquire));
        try t.expect(std.meta.eql(capability, fixture.driver.session.capability.?));
        try t.expectEqual(@as(u64, 1), owner.test_finalization_nonce);
        try t.expect(fixture.driver.session.actual_report == null and !fixture.driver.joined);
        try t.expectError(error.InvalidState, owner.destroyQuiescent());
        try t.expectError(error.InvalidState, fixture.prepare());
        try t.expectError(error.InvalidState, fixture.resumePending());
        if (fault == .after_store) try t.expectError(error.InvalidState, fixture.driver.gate.resumeAfterPending(fixture.driver.gate.epoch, capability.park.sequence));
        var wrong = capability;
        wrong.nonce += 1;
        try t.expectError(error.InvalidState, fixture.finalize(wrong));
        try t.expectEqual(@as(usize, 1), fixture.driver.seal_attempts);
        try t.expect(fixture.driver.owner_alive and owner.owned_streaming == service);
        const report = try fixture.finalize(capability);
        try t.expectEqual(@as(u64, 0), report.sample_leases);
        try t.expectEqual(@as(u64, 0), report.live_instances);
        try t.expectEqual(@as(usize, 2), fixture.driver.seal_attempts);
        try t.expect(fixture.driver.gate.stopped.load(.acquire));
    }
}

// This source-lifetime seam deliberately dispatches no Play/Live tick/Render and
// holds actual DeviceQuiescence from registration through real Worker join.
// Its borrowed-set proof does not enable public Live admission or full replay.
const JoinedFixture = struct {
    const order = f.rt.capture_order;
    run: *f.runtime.Run,
    provider: *source.Provider,
    driver: Driver = .{},
    token: Renderer.DeviceQuiescence = undefined,
    control_lane: order.Storage(128) = .{},
    control_operations: u64 = 0,
    render_lane: order.Storage(8) = .{},
    worker_lane: order.RoleCollector = .{},
    worker_records: [256]order.Record = undefined,
    result_attempts: usize = 0,
    result_errors: usize = 0,
    reentry_rejections: usize = 0,
    bad_result_order: bool = false,
    ticket: ?f.music.MusicLoadTicketV1 = null,
    close_failures: usize = 0,
    hook_probe: ?*JoinedHookProbe = null,
    mapping_probe: bool = false,
    mapped_result_attempts: usize = 0,
    probe_published_identity: bool = false,
    published_identity_checks: usize = 0,
    unmapped_result_attempts: usize = 0,

    fn roles(self: *JoinedFixture) order.Roles {
        return .{ .control = &self.control_lane.collector, .render = &self.render_lane.collector, .worker = &self.worker_lane };
    }
    fn ended(raw: *anyopaque, result: anyerror!bool) void {
        const self: *JoinedFixture = @ptrCast(@alignCast(raw));
        self.result_attempts += 1;
        if (self.mapping_probe) {
            if (self.driver.requested_main) |main| {
                const mapping = self.driver.workerMapping() orelse {
                    self.bad_result_order = true;
                    return;
                };
                if (mapping.main != main or mapping.role_operation != self.driver.bootstrap.worker_operation or mapping.role != .worker) self.bad_result_order = true;
                self.mapped_result_attempts += 1;
            } else {
                if (self.driver.workerMapping() != null) self.bad_result_order = true;
                self.unmapped_result_attempts += 1;
            }
        }
        if (self.hook_probe) |probe| {
            probe.end_attempts += 1;
            if (self.provider.counts.closed != 0) probe.close_end_attempts += 1;
            if (self.driver.bootstrap.service) |service| {
                if (!std.meta.eql(service.test_checkpoint_hook, @as(?f.rt.streaming.stream.TestCheckpointHook, probe.hooks().checkpoint)) or
                    !std.meta.eql(service.test_worker_clock_hook, @as(?f.rt.streaming.stream.TestWorkerClockHook, probe.hooks().worker_clock))) probe.lifetime_error = true;
            }
            if (!std.meta.eql(self.run.control.test_live_readiness_checkpoint_hook, @as(?f.rt.CausalReplayHooks, probe.hooks().control_readiness))) probe.lifetime_error = true;
        }
        _ = result catch failed: {
            self.result_errors += 1;
            break :failed false;
        };
        const bootstrap = &self.driver.bootstrap;
        if (self.probe_published_identity and bootstrap.stage == .published) {
            const service = bootstrap.service.?;
            bootstrap.validatePublishedServiceIdentity(service) catch {
                self.bad_result_order = true;
                return;
            };
            // This is the genuine Worker result callback before lane end. The
            // full parked predicate must still reject its actual active state.
            if (bootstrap.validateServiceBorrow(service, false)) |_| {
                self.bad_result_order = true;
            } else |err| {
                if (err != error.InvalidState) self.bad_result_order = true else self.published_identity_checks += 1;
            }
        }
        if (!bootstrap.worker_active or bootstrap.entry_permit or bootstrap.worker_begin_attempts != bootstrap.worker_end_attempts + 1 or
            self.driver.begin_attempts.load(.acquire) != self.driver.end_attempts.load(.acquire) + 1) self.bad_result_order = true;
        // The one-use entry was consumed by the actual call. A callback cannot
        // enter the owner twice under the same wrapper or change its failure ledger.
        const before = self.run.owner.worker_failure.load(.acquire);
        _ = self.run.owner.workerOneV1() catch |err| {
            if (err == error.InvalidState and self.run.owner.worker_failure.load(.acquire) == before) {
                self.reentry_rejections += 1;
                return;
            }
            self.bad_result_order = true;
            return;
        };
        self.bad_result_order = true;
    }
    fn create(bytes: []const u8, fault: source.Fault, poison: bool, start: bool) !*JoinedFixture {
        return createWithStartupHook(bytes, fault, poison, start, null);
    }
    fn createWithStartupHook(bytes: []const u8, fault: source.Fault, poison: bool, start: bool, foreign: ?*ForeignJoinedCollectionHook) !*JoinedFixture {
        return createConfigured(bytes, fault, poison, start, foreign, null);
    }
    fn createConfigured(bytes: []const u8, fault: source.Fault, poison: bool, start: bool, foreign: ?*ForeignJoinedCollectionHook, hook_probe: ?*JoinedHookProbe) !*JoinedFixture {
        const self = try a.create(JoinedFixture);
        var self_owned = true;
        errdefer if (self_owned) a.destroy(self);
        const run = try f.runtime.Run.create(.{ .kind = .authoring, .control_driver = .integrated, .quantum_frames = 256 });
        var ordinary = true;
        errdefer if (ordinary) run.finish() catch @panic("unregistered owner cleanup retained custody");
        const provider = try source.Provider.create(a, bytes, fault);
        var provider_owned = true;
        errdefer if (provider_owned) provider.destroy() catch @panic("unregistered provider cleanup retained custody");
        self.* = .{ .run = run, .provider = provider, .hook_probe = hook_probe };
        try self.control_lane.initInPlace(.control);
        try self.render_lane.initInPlace(.render);
        try self.worker_lane.initInPlace(.worker, self.worker_records[0..if (poison) 1 else self.worker_records.len]);
        self.token = try run.renderer.acquireDeviceQuiescence();
        var token_owned = true;
        errdefer if (token_owned) run.renderer.releaseDeviceQuiescence(self.token) catch @panic("unregistered quiescence retained custody");
        if (foreign) |hook| run.control.test_before_collection_hook = .{ .context = hook, .call = ForeignJoinedCollectionHook.call };
        var clear_failed_hook = true;
        errdefer {
            if (clear_failed_hook) run.control.test_before_collection_hook = null;
        }
        try self.driver.initJoinedHooks(run.owner, self.roles(), bytes, provider.provider(), self.token, .{ .context = self, .emit = ended }, if (hook_probe) |probe| probe.hooks() else null);
        clear_failed_hook = false;
        ordinary = false;
        provider_owned = false;
        token_owned = false;
        // Spawn failure uses the real no-thread empty-owner path. Storage is
        // released only after actual ordinary destruction, never by old errdefers.
        if (start) self.driver.start() catch |err| {
            self.finish() catch @panic("failed spawn cleanup retained custody");
            self_owned = false;
            return err;
        };
        return self;
    }
    fn step(self: *JoinedFixture) !bool {
        return self.driver.one(false);
    }
    fn load(self: *JoinedFixture, bytes: []const u8) !void {
        const ticket = try self.run.owner.loadBankWithSources(bytes, self.provider.provider());
        self.ticket = ticket;
        try t.expect(try self.step());
        const result = try self.run.owner.pollLoad(ticket);
        try t.expect(result == .ready);
        self.run.bank = result.ready.bank;
        try self.run.owner.acknowledgeLoad(ticket);
        self.ticket = null;
        try t.expectEqual(.published, self.driver.bootstrap.stage);
        try t.expect(self.driver.bootstrap.candidate == null and self.run.owner.generation.?.test_live_bootstrap == null);
        try t.expect(self.driver.bootstrap.service == self.run.owner.owned_streaming);
    }
    fn shutdownAndRollback(self: *JoinedFixture) !void {
        if (!self.run.owner.shutdown_requested.load(.acquire)) {
            try self.run.owner.shutdown();
            // Drain the genuine queued shutdown through the existing integrated
            // Control API. No Live admission or Render occurs under this token.
            for (0..2) |_| {
                if (self.run.owner.control_torn_down or self.driver.session.blocked()) return error.InvalidState;
                self.control_operations += 1;
                self.control_lane.collector.begin(self.control_operations);
                self.run.pump() catch |err| {
                    self.control_lane.collector.end(1);
                    return err;
                };
                self.control_lane.collector.end(0);
            }
        }
        if (self.ticket) |ticket| {
            for (0..f.resource_count + 4) |_| {
                const result = try self.run.owner.pollLoad(ticket);
                if (result != .pending) {
                    try self.run.owner.acknowledgeLoad(ticket);
                    self.ticket = null;
                    return;
                }
                _ = self.step() catch |err| {
                    if (err != error.SourceCloseFailed) return err;
                    self.close_failures += 1;
                    continue;
                };
            }
            return error.JoinedRollbackDidNotFinish;
        }
    }
    fn boundary(self: *JoinedFixture) !Binding.Capability {
        try self.shutdownAndRollback();
        for (0..f.resource_count + 4) |_| {
            const outcome = self.driver.prepare(self.token) catch |err| {
                if (err != error.DrainPending) return err;
                if (self.driver.session.blocked()) return error.UnexpectedFinalCapability;
                try self.driver.resumePending();
                _ = self.step() catch |worker_err| {
                    if (worker_err != error.SourceCloseFailed) return worker_err;
                    self.close_failures += 1;
                    continue;
                };
                continue;
            };
            return switch (outcome) {
                .ready_for_final_free => |capability| capability,
                .destroyed => error.UnexpectedEarlyFree,
            };
        }
        return error.JoinedBoundaryDidNotFinish;
    }
    fn empty(self: *JoinedFixture) !void {
        try self.shutdownAndRollback();
        for (0..f.resource_count + 4) |_| {
            _ = self.driver.destroyEmpty(self.token) catch |err| {
                if (err != error.DrainPending or self.driver.thread == null) return err;
                try self.driver.resumePending();
                _ = self.step() catch |worker_err| {
                    if (worker_err != error.SourceCloseFailed) return worker_err;
                    self.close_failures += 1;
                    continue;
                };
                continue;
            };
            return;
        }
        return error.JoinedEmptyDidNotFinish;
    }
    fn finish(self: *JoinedFixture) !void {
        if (self.driver.owner_alive) {
            if (self.driver.bootstrap.published_generation != null) {
                const capability = if (self.driver.session.capability) |value| value else try self.boundary();
                _ = try self.driver.finalize(capability);
            } else try self.empty();
        }
        if (!self.driver.joined) {
            if (self.driver.session.phase.load(.acquire) == .destroyed_empty) try self.driver.stopAndJoinEmpty() else try self.driver.joinAfterDestroyed();
        }
        try t.expect(!self.bad_result_order);
        try t.expectEqual(self.result_attempts, self.reentry_rejections);
        try t.expectEqual(self.driver.begin_attempts.load(.acquire), self.driver.end_attempts.load(.acquire));
        try t.expectEqual(self.driver.bootstrap.worker_begin_attempts, self.driver.bootstrap.worker_end_attempts);
        try self.run.renderer.releaseDeviceQuiescence(self.token);
        try t.expectEqual(self.provider.counts.opened, self.provider.counts.closed);
        try self.provider.destroy();
        a.destroy(self.run.renderer);
        a.destroy(self.run.control);
        a.destroy(self.run);
        a.destroy(self);
    }
};

test "joined actual Service borrow survives real close retry and ends after exact final Worker ACK" {
    const bytes = try compiledBank();
    defer a.free(bytes);
    for ([_]bool{ false, true }) |poison| {
        const fixture = try JoinedFixture.create(bytes, .{ .fail_close_call = 1 }, poison, true);
        defer fixture.finish() catch @panic("joined published cleanup retained custody");
        const owner = fixture.run.owner;
        const before = owner.worker_failure.load(.acquire);
        try t.expectError(error.InvalidState, owner.workerOneV1());
        try t.expect(owner.worker_thread == null and owner.worker_failure.load(.acquire) == before);
        try fixture.load(bytes);
        try t.expectError(error.InvalidMode, owner.validateLiveTickModeV1());
        const service = owner.owned_streaming.?;
        try t.expect(service.prerequisite_order.?.worker == &fixture.worker_lane);
        const capability = try fixture.boundary();
        try t.expectEqual(@as(usize, 1), fixture.close_failures);
        try t.expectEqual(@as(usize, f.resource_count), fixture.provider.counts.closed);
        try t.expectEqual(@as(usize, f.resource_count + 1), fixture.provider.counts.close_attempts);
        try t.expectEqual(fixture.driver.end_attempts.load(.acquire), fixture.driver.ack_end_attempts.load(.acquire));
        try t.expectEqual(fixture.driver.bootstrap.worker_begin_attempts, fixture.driver.bootstrap.worker_end_attempts);
        try t.expect(fixture.driver.end_observer != null and service.prerequisite_order != null);
        if (poison) try t.expect(fixture.worker_lane.incomplete());
        fixture.driver.seal_fault = .after_store;
        try t.expectError(error.TestAfterSeal, fixture.driver.finalize(capability));
        try t.expect(fixture.driver.gate.stopped.load(.acquire));
        try t.expect(service.prerequisite_order != null and fixture.driver.end_observer != null);
        fixture.driver.fail_after_borrow_end_once = true;
        try t.expectError(error.TestAfterBorrowEnd, fixture.driver.finalize(capability));
        try t.expectEqual(.borrow_ended, fixture.driver.session.phase.load(.acquire));
        try t.expectEqual(.published_ended, fixture.driver.bootstrap.stage);
        try t.expect(service.prerequisite_order == null and fixture.driver.end_observer == null);
        try t.expect(fixture.driver.owner_alive and owner.owned_streaming == service);
        try t.expectError(error.InvalidState, fixture.driver.resumePending());
        try t.expectError(error.InvalidState, owner.destroyQuiescent());
        try t.expect(std.meta.eql(capability, fixture.driver.session.capability.?));
        const report = try fixture.driver.finalize(capability);
        try t.expectEqual(@as(u64, 0), report.sample_leases);
        try t.expectEqual(@as(u64, 0), report.live_instances);
        try fixture.driver.joinAfterDestroyed();
        try t.expectError(error.InvalidState, fixture.driver.finalize(capability));
        try t.expectEqual(@as(usize, 1), fixture.driver.bootstrap.borrow_ends);
        try t.expect(!fixture.bad_result_order);
        try t.expectEqual(fixture.result_attempts, fixture.reentry_rejections);
    }
}

test "joined never-loaded owners use actual empty destruction before stop and join" {
    const bytes = try compiledBank();
    defer a.free(bytes);
    for ([_]bool{ false, true }) |started| {
        const fixture = try JoinedFixture.create(bytes, .{}, false, started);
        defer fixture.finish() catch @panic("joined empty cleanup retained custody");
        try t.expectError(error.InvalidState, fixture.run.owner.destroyQuiescent());
        try fixture.empty();
        try t.expect(!fixture.driver.owner_alive and fixture.driver.session.capability == null);
        try t.expectEqual(.destroyed_empty, fixture.driver.session.phase.load(.acquire));
        try t.expectEqual(@as(usize, 0), fixture.provider.counts.opened);
        fixture.driver.fail_empty_stop_once = true;
        try t.expectError(error.TestEmptyStop, fixture.driver.stopAndJoinEmpty());
        try t.expect(!fixture.driver.owner_alive and !fixture.driver.joined);
        try t.expectError(error.InvalidState, fixture.driver.destroyEmpty(fixture.token));
        try fixture.driver.stopAndJoinEmpty();
        try t.expect(fixture.driver.joined and fixture.driver.thread == null);
        try t.expectError(error.InvalidState, fixture.driver.start());
    }
}

const ForeignJoinedHook = struct {
    calls: usize = 0,
    fn call(raw: *anyopaque, _: f.rt.streaming.stream.TestSupplyPoint) void {
        const self: *ForeignJoinedHook = @ptrCast(@alignCast(raw));
        self.calls += 1;
    }
};

test "joined transfer rejects a foreign actual Service hook before publication or partial borrow clear" {
    const bytes = try compiledBank();
    defer a.free(bytes);
    const fixture = try JoinedFixture.create(bytes, .{}, false, true);
    defer fixture.finish() catch @panic("joined foreign-binding cleanup retained custody");
    const owner = fixture.run.owner;
    const ticket = try owner.loadBankWithSources(bytes, fixture.provider.provider());
    fixture.ticket = ticket;
    try t.expect(try fixture.step());
    const candidate = fixture.driver.bootstrap.candidate.?;
    const service = fixture.driver.bootstrap.service.?;
    var foreign: ForeignJoinedHook = .{};
    service.test_supply_hook = .{ .context = &foreign, .call = ForeignJoinedHook.call };
    try t.expectError(error.InvalidState, owner.pollLoad(ticket));
    try t.expect(owner.generation == null and owner.owned_streaming == null and owner.service_custody == null and owner.control.streaming_service == null);
    try t.expect(candidate.test_live_bootstrap == &fixture.driver.bootstrap and candidate.owns_service and candidate.service_custody == null);
    try t.expect(service.test_supply_hook.?.context == @as(*anyopaque, @ptrCast(&foreign)) and service.prerequisite_order.?.worker == &fixture.worker_lane);
    try t.expectEqual(@as(usize, 0), foreign.calls);
    service.test_supply_hook = null; // Restore only the foreign test binding.
    const ready = try owner.pollLoad(ticket);
    try t.expect(ready == .ready);
    fixture.run.bank = ready.ready.bank;
    try owner.acknowledgeLoad(ticket);
    fixture.ticket = null;
    const capability = try fixture.boundary();
    service.live_availability_points = false;
    try t.expectError(error.InvalidState, fixture.driver.finalize(capability));
    try t.expect(!fixture.driver.gate.stopped.load(.acquire) and service.prerequisite_order != null and fixture.driver.end_observer != null);
    try t.expectEqual(.issued, fixture.driver.session.phase.load(.acquire));
    service.live_availability_points = true;
    var wrong = capability;
    wrong.nonce += 1;
    try t.expectError(error.InvalidState, fixture.driver.finalize(wrong));
    _ = try fixture.driver.finalize(capability);
    try fixture.driver.joinAfterDestroyed();
}

test "joined real partial-open cancellation and attach rejection close unpublished candidates before empty stop" {
    const bytes = try compiledBank();
    defer a.free(bytes);
    const Failure = enum { partial_open, cancel, attach_reject };
    inline for (.{ Failure.partial_open, Failure.cancel, Failure.attach_reject }) |kind| {
        const fixture = try JoinedFixture.create(bytes, .{ .fail_open_call = if (kind == .partial_open) 2 else null, .fail_close_call = 1 }, false, true);
        defer fixture.finish() catch @panic("joined failed candidate cleanup retained custody");
        const owner = fixture.run.owner;
        const ticket = try owner.loadBankWithSources(bytes, fixture.provider.provider());
        fixture.ticket = ticket;
        try t.expect(try fixture.step());
        const candidate = fixture.driver.bootstrap.candidate.?;
        const service = fixture.driver.bootstrap.service.?;
        try t.expectEqual(.candidate_borrowed, fixture.driver.bootstrap.stage);
        if (kind == .attach_reject) {
            owner.control.stopAccepting(); // Original attach rejects before any Service attachment mutation.
            const result = try owner.pollLoad(ticket);
            try t.expect(result == .pending);
            try t.expectEqual(f.music.MusicRuntimeFailureV1.invalid_state, owner.load.failure.?);
            try t.expect(candidate.owns_service and candidate.service_custody == null and candidate.test_live_bootstrap == &fixture.driver.bootstrap);
            try t.expect(!service.runtime_attached and owner.control.streaming_service == null and owner.service_custody == null);
        }
        try fixture.shutdownAndRollback();
        try t.expectEqual(@as(usize, 1), fixture.close_failures);
        try t.expectEqual(.borrow_ended, fixture.driver.bootstrap.stage);
        try t.expectEqual(@as(usize, 1), fixture.driver.bootstrap.borrow_ends);
        try t.expect(fixture.driver.bootstrap.candidate == null and fixture.driver.bootstrap.service == null and fixture.driver.bootstrap.published_generation == null);
        try t.expectEqual(@as(usize, if (kind == .partial_open) 1 else f.resource_count), fixture.provider.counts.closed);
        try t.expectEqual(fixture.provider.counts.opened, fixture.provider.counts.closed);
        try fixture.empty();
        try t.expect(fixture.driver.session.capability == null and !fixture.driver.owner_alive);
        try fixture.driver.stopAndJoinEmpty();
        try t.expect(!fixture.bad_result_order and fixture.result_errors == 1);
    }
}

const ForeignJoinedCollectionHook = struct {
    calls: usize = 0,
    fn call(raw: *anyopaque) void {
        const self: *ForeignJoinedCollectionHook = @ptrCast(@alignCast(raw));
        self.calls += 1;
    }
};

test "joined foreign Control collection hook rejects startup and finalization without partial clear" {
    const bytes = try compiledBank();
    defer a.free(bytes);
    var foreign: ForeignJoinedCollectionHook = .{};
    // Actual constructor failure unwinds the unregistered owner/provider with
    // the hook cleared first, not through a fictitious Service capability.
    try t.expectError(error.InvalidState, JoinedFixture.createWithStartupHook(bytes, .{}, false, false, &foreign));
    try t.expectEqual(@as(usize, 0), foreign.calls);
    const fixture = try JoinedFixture.create(bytes, .{}, false, true);
    defer fixture.finish() catch @panic("joined Control-inventory cleanup retained custody");
    try fixture.load(bytes);
    const capability = try fixture.boundary();
    const owner = fixture.run.owner;
    const service = owner.owned_streaming.?;
    owner.control.test_before_collection_hook = .{ .context = &foreign, .call = ForeignJoinedCollectionHook.call };
    var installed = true;
    defer {
        if (installed) fixture.run.control.test_before_collection_hook = null;
    }
    try t.expectError(error.InvalidState, fixture.driver.finalize(capability));
    try t.expectEqual(.issued, fixture.driver.session.phase.load(.acquire));
    try t.expect(!fixture.driver.gate.stopped.load(.acquire) and fixture.driver.owner_alive);
    try t.expect(service.prerequisite_order != null and fixture.driver.end_observer != null);
    try t.expectEqual(@as(usize, 0), foreign.calls);
    try t.expect(std.meta.eql(capability, fixture.driver.session.capability.?));
    owner.control.test_before_collection_hook = null;
    installed = false;
    const report = try fixture.driver.finalize(capability);
    try t.expectEqual(@as(u64, 0), report.sample_leases);
    try t.expectEqual(@as(u64, 0), report.live_instances);
    try fixture.driver.joinAfterDestroyed();
}

const JoinedHookProbe = struct {
    native: ?*NativeProbe = null,
    clock: Binding.JoinedClock = .{},
    prepare_before: usize = 0,
    prepare_after: usize = 0,
    acceptance_calls: usize = 0,
    readiness_calls: usize = 0,
    clock_calls: usize = 0,
    end_attempts: usize = 0,
    close_end_attempts: usize = 0,
    lifetime_error: bool = false,
    fn init(self: *JoinedHookProbe) !void {
        try self.clock.init(self, null);
    }
    fn hooks(self: *JoinedHookProbe) Binding.Hooks {
        return .{
            .checkpoint = .{ .context = self, .call = point },
            .acceptance = .{ .context = self, .call = acceptance },
            .worker_clock = .{ .context = self, .observe = observed, .joined = &self.clock },
            .control_readiness = .{ .context = self, .checkpoint = readiness },
            .native = if (self.native) |value| value.hooks() else null,
        };
    }
    fn point(raw: *anyopaque, value: f.rt.streaming.stream.OfflineCheckpoint) void {
        const self: *JoinedHookProbe = @ptrCast(@alignCast(raw));
        if (value.site == .service_prepare_claim and value.edge == .before) self.prepare_before += 1;
        if (value.site == .service_prepare_idle and value.edge == .after) self.prepare_after += 1;
    }
    fn acceptance(raw: *anyopaque, _: f.rt.streaming.stream.AcceptanceStage, _: usize) void {
        const self: *JoinedHookProbe = @ptrCast(@alignCast(raw));
        self.acceptance_calls += 1;
    }
    fn readiness(raw: *anyopaque, _: f.rt.CausalReplayPoint) void {
        const self: *JoinedHookProbe = @ptrCast(@alignCast(raw));
        self.readiness_calls += 1;
    }
    fn observed(raw: *anyopaque, _: f.rt.streaming.stream.WorkerClockStage, _: u64, _: f.rt.streaming.stream.OfflineClockSample) void {
        const self: *JoinedHookProbe = @ptrCast(@alignCast(raw));
        self.clock_calls += 1;
    }
    fn foreignPoint(_: *anyopaque, _: f.rt.streaming.stream.OfflineCheckpoint) void {}
    fn foreignNext(_: *anyopaque, _: f.rt.streaming.stream.WorkerClockStage, _: u64) ?f.rt.streaming.stream.OfflineClockSample {
        return null;
    }
    fn legacyClock(_: *anyopaque, _: f.rt.streaming.stream.WorkerClockStage, _: u64) f.rt.streaming.stream.OfflineClockSample {
        return .{ .value = 0, .available = false };
    }
};

test "joined exact callback table spans real preparation close retry seal and post-free join" {
    const bytes = try compiledBank();
    defer a.free(bytes);
    var probe: JoinedHookProbe = .{};
    try probe.init();
    var invalid = probe.hooks();
    invalid.worker_clock.replay = JoinedHookProbe.legacyClock;
    try t.expectError(error.InvalidState, invalid.validateInitial());
    const fixture = try JoinedFixture.createConfigured(bytes, .{ .fail_close_call = 1 }, true, true, null, &probe);
    defer fixture.finish() catch @panic("joined exact-hook cleanup retained custody");
    // A second real owner must reject the already claimed mutable clock state
    // before committing either backlink or starting another Worker.
    const first_claim = probe.clock.session;
    try t.expectError(error.InvalidState, JoinedFixture.createConfigured(bytes, .{}, false, false, null, &probe));
    try t.expect(probe.clock.session == first_claim and first_claim == @as(?*anyopaque, @ptrCast(&fixture.driver.session)));
    try t.expect(fixture.run.owner.test_finalization == &fixture.driver.session);
    try fixture.load(bytes);
    try t.expectEqual(@as(usize, f.resource_count), probe.prepare_before);
    try t.expectEqual(probe.prepare_before, probe.prepare_after);
    try t.expect(fixture.worker_lane.incomplete());
    // Proof health is separate from lifetime. This genuine post-return abort
    // cannot revoke close/result/end or clear any installed callback early.
    probe.clock.abortAfterReturn();
    const capability = try fixture.boundary();
    try t.expectEqual(@as(usize, 1), fixture.close_failures);
    try t.expect(probe.acceptance_calls != 0 and probe.close_end_attempts != 0);
    try t.expectEqual(fixture.result_attempts, probe.end_attempts);
    try t.expect(!probe.lifetime_error);
    const service = capability.service;
    const original = service.test_checkpoint_hook.?;
    service.test_checkpoint_hook.?.call = JoinedHookProbe.foreignPoint;
    try t.expectError(error.InvalidState, fixture.driver.finalize(capability));
    try t.expect(!fixture.driver.gate.stopped.load(.acquire));
    try t.expect(service.test_worker_clock_hook != null and fixture.run.control.test_live_readiness_checkpoint_hook != null);
    service.test_checkpoint_hook = original;
    probe.clock.next = JoinedHookProbe.foreignNext;
    try t.expectError(error.InvalidState, fixture.driver.finalize(capability));
    try t.expect(!fixture.driver.gate.stopped.load(.acquire) and service.test_worker_clock_hook != null);
    probe.clock.next = null; // Restore only the registered decision identity.
    fixture.driver.fail_after_borrow_end_once = true;
    try t.expectError(error.TestAfterBorrowEnd, fixture.driver.finalize(capability));
    try t.expect(service.test_checkpoint_hook == null and service.test_acceptance_hook == null and service.test_worker_clock_hook == null);
    try t.expect(fixture.run.control.test_live_readiness_checkpoint_hook == null and fixture.driver.end_observer == null);
    try t.expectEqual(.host_abort, probe.clock.failure);
    _ = try fixture.driver.finalize(capability);
    try fixture.driver.joinAfterDestroyed();
}

test "joined exact callback table survives failed candidate and empty-owner stop retry" {
    const bytes = try compiledBank();
    defer a.free(bytes);
    const Case = enum { never_started, partial_open, changed_clock };
    inline for (.{ Case.never_started, Case.partial_open, Case.changed_clock }) |case| {
        const started = case != .never_started;
        var probe: JoinedHookProbe = .{};
        try probe.init();
        const fixture = try JoinedFixture.createConfigured(bytes, .{ .fail_open_call = 2 }, false, started, null, &probe);
        defer fixture.finish() catch @panic("joined exact-hook empty cleanup retained custody");
        if (started) {
            fixture.ticket = try fixture.run.owner.loadBankWithSources(bytes, fixture.provider.provider());
            if (case == .changed_clock) probe.clock.next = JoinedHookProbe.foreignNext;
            try t.expect(try fixture.step());
            if (case == .changed_clock) {
                // Real Worker preparation rejects before allocating a Service
                // or opening any provider source, not only at publication.
                try t.expectEqual(f.music.MusicRuntimeFailureV1.invalid_state, fixture.run.owner.load.failure.?);
                try t.expect(fixture.driver.bootstrap.service == null and fixture.driver.bootstrap.candidate == null);
                try t.expectEqual(@as(usize, 0), fixture.driver.bootstrap.installs);
                try t.expectEqual(@as(usize, 0), fixture.provider.counts.opened);
                try t.expectEqual(@as(usize, 0), probe.prepare_before);
                probe.clock.next = null;
            } else {
                try t.expectEqual(@as(usize, 1), probe.prepare_before);
                try t.expectEqual(probe.prepare_before, probe.prepare_after);
            }
        }
        probe.clock.abortAfterReturn();
        try fixture.empty();
        try t.expect(!fixture.driver.owner_alive);
        try t.expect(fixture.run.control.test_live_readiness_checkpoint_hook != null);
        fixture.driver.fail_empty_stop_once = true;
        try t.expectError(error.TestEmptyStop, fixture.driver.stopAndJoinEmpty());
        try t.expect(fixture.run.control.test_live_readiness_checkpoint_hook != null and fixture.driver.end_observer != null);
        try fixture.driver.stopAndJoinEmpty();
        try t.expect(fixture.run.control.test_live_readiness_checkpoint_hook == null and fixture.driver.end_observer == null);
        try t.expect(fixture.driver.joined and !probe.lifetime_error);
        if (started) try t.expect(fixture.driver.worker_exited.load(.acquire));
    }
}

// This small adapter uses the same real joined owner/Worker fixture. Main IDs
// identify actual dispatcher calls; no expected tape value sets a role counter.
const MappedLifecycle = struct {
    fixture: *JoinedFixture,
    main: u64 = 0,
    control_calls: u64 = 0,
    worker_calls: u64 = 0,
    unmapped_workers: u64 = 0,
    pending: usize = 0,

    fn next(self: *MappedLifecycle) u64 {
        self.main += 1;
        return self.main;
    }
    fn drain(lane: *f.rt.capture_order.RoleCollector, mapping: Driver.Mapping) !void {
        var begins: usize = 0;
        var ends: usize = 0;
        while (lane.pop()) |record| {
            try t.expectEqual(mapping.role, record.role);
            try t.expectEqual(mapping.role_operation, record.operation);
            if (record.kind == .begin) begins += 1;
            if (record.kind == .end) ends += 1;
        }
        if (!lane.incomplete()) {
            try t.expectEqual(@as(usize, 1), begins);
            try t.expectEqual(@as(usize, 1), ends);
        }
    }
    fn control(self: *MappedLifecycle, comptime method: anytype, args: anytype) @typeInfo(@TypeOf(method)).@"fn".return_type.? {
        const driver = &self.fixture.driver;
        const mapping = try driver.beginControl(self.next(), .ordinary);
        self.control_calls += 1;
        var failed = true;
        defer {
            driver.endControl(mapping, failed) catch @panic("mapped Control end retained custody");
            drain(&self.fixture.control_lane.collector, mapping) catch @panic("mapped Control evidence failed");
        }
        const result = try @call(.auto, method, args);
        failed = false;
        return result;
    }
    fn worker(self: *MappedLifecycle) !bool {
        const driver = &self.fixture.driver;
        const main = self.next();
        const result = driver.oneMapped(main);
        self.worker_calls += 1;
        const mapping = driver.workerMapping() orelse return error.MissingActualWorkerMapping;
        try t.expectEqual(main, mapping.main);
        try t.expectEqual(self.worker_calls + self.unmapped_workers, mapping.role_operation);
        try t.expect(mapping.driver == driver and mapping.session == &driver.session);
        try t.expectEqual(driver.begin_attempts.load(.acquire), driver.end_attempts.load(.acquire));
        try drain(&self.fixture.worker_lane, mapping);
        return result;
    }
    fn prepare(self: *MappedLifecycle) !Binding.Outcome {
        const driver = &self.fixture.driver;
        if (driver.current_park == null) _ = try driver.park();
        const mapping = try driver.beginControl(self.next(), .finalization);
        self.control_calls += 1;
        var failed = true;
        defer {
            driver.endControl(mapping, failed) catch @panic("mapped prepare end retained custody");
            drain(&self.fixture.control_lane.collector, mapping) catch @panic("mapped prepare evidence failed");
        }
        const result = try driver.prepareObserved(self.fixture.token);
        failed = false;
        return result;
    }
    fn final(self: *MappedLifecycle, capability: Binding.Capability) !Binding.Report {
        const driver = &self.fixture.driver;
        const mapping = try driver.beginControl(self.next(), .finalization);
        self.control_calls += 1;
        var failed = true;
        defer {
            driver.endControl(mapping, failed) catch @panic("post-free mapped end retained storage");
            drain(&self.fixture.control_lane.collector, mapping) catch @panic("post-free mapped evidence failed");
        }
        const report = try driver.finalizeObserved(capability);
        failed = false;
        return report;
    }
};

test "joined mappings follow actual load Worker shutdown and final free with independent role IDs" {
    const bytes = try compiledBank();
    defer a.free(bytes);
    const fixture = try JoinedFixture.create(bytes, .{ .fail_close_call = 1 }, false, true);
    defer fixture.finish() catch @panic("mapped actual lifetime retained custody");
    const driver = &fixture.driver;
    var calls: MappedLifecycle = .{ .fixture = fixture };
    fixture.mapping_probe = true;
    try t.expectError(error.InvalidState, driver.beginControl(0, .ordinary));
    var copied_driver = driver.*;
    try t.expectError(error.InvalidState, copied_driver.beginControl(1, .ordinary));
    const first = try driver.beginControl(calls.next(), .ordinary);
    calls.control_calls += 1;
    const ticket = try fixture.run.owner.loadBankWithSources(bytes, fixture.provider.provider());
    fixture.ticket = ticket;
    try t.expectError(error.InvalidState, driver.beginControl(2, .ordinary));
    var foreign = first;
    foreign.session = &copied_driver.session;
    try t.expectError(error.InvalidState, driver.endControl(foreign, false));
    var mutated = first;
    mutated.role_operation += 1;
    try t.expectError(error.InvalidState, driver.endControl(mutated, false));
    const exact_copy = first;
    try driver.endControl(exact_copy, false);
    try t.expectError(error.InvalidState, driver.endControl(first, false));
    try MappedLifecycle.drain(&fixture.control_lane.collector, first);
    try t.expect(try calls.worker());
    _ = try fixture.step(); // a genuine legacy/unmapped call clears prior mapping
    calls.unmapped_workers += 1;
    try t.expect(driver.workerMapping() == null);
    // The old call still owns its actual native Worker span. Drain that complete
    // role-local evidence without inventing a corresponding global main.
    while (fixture.worker_lane.pop()) |_| {}
    const result = try calls.control(Owner.pollLoad, .{ fixture.run.owner, ticket });
    try t.expect(result == .ready);
    fixture.run.bank = result.ready.bank;
    try calls.control(Owner.acknowledgeLoad, .{ fixture.run.owner, ticket });
    fixture.ticket = null;
    try t.expectEqual(.published, driver.bootstrap.stage);
    try t.expectError(error.InvalidState, driver.beginRender(calls.next()));
    try t.expectEqual(@as(u64, 0), driver.render_begin_attempts);
    try fixture.run.renderer.releaseDeviceQuiescence(fixture.token);
    const render_mapping = try driver.beginRender(calls.next());
    const pcm = try fixture.run.render(32);
    a.free(pcm);
    try driver.endRender(render_mapping, false);
    try t.expectError(error.InvalidState, driver.endRender(render_mapping, false));
    try MappedLifecycle.drain(&fixture.render_lane.collector, render_mapping);
    fixture.token = try fixture.run.renderer.acquireDeviceQuiescence();
    try t.expectEqual(@as(u64, 1), driver.render_operations);
    try t.expectError(error.InvalidState, driver.beginControl(1, .ordinary));
    try calls.control(Owner.shutdown, .{fixture.run.owner});
    for (0..2) |_| try calls.control(f.runtime.Run.pump, .{fixture.run});
    var capability: ?Binding.Capability = null;
    for (0..f.resource_count + 4) |_| {
        const outcome = calls.prepare() catch |err| {
            if (err != error.DrainPending) return err;
            calls.pending += 1;
            const observed = driver.last_boundary orelse return error.MissingActualBoundary;
            try t.expect(observed.owner_alive and observed.control_torn_down == fixture.run.owner.control_torn_down and !observed.capability_issued);
            try driver.resumePending();
            _ = calls.worker() catch |worker_err| {
                if (worker_err != error.SourceCloseFailed) return worker_err;
                fixture.close_failures += 1;
                continue;
            };
            continue;
        };
        capability = switch (outcome) {
            .ready_for_final_free => |value| value,
            .destroyed => return error.UnexpectedEarlyFree,
        };
        break;
    }
    const actual_capability = capability orelse return error.MappedBoundaryDidNotFinish;
    try t.expect(calls.pending > 0);
    try t.expectEqual(@as(usize, 1), fixture.close_failures);
    try t.expect(driver.last_boundary.?.owner_alive and driver.last_boundary.?.control_torn_down.? and driver.last_boundary.?.capability_issued);
    const report = try calls.final(actual_capability);
    const final_boundary = driver.last_boundary.?;
    try t.expect(!final_boundary.owner_alive and final_boundary.control_torn_down == null);
    try t.expectEqual(.destroyed, final_boundary.phase);
    try t.expectEqualDeep(report, final_boundary.report.?);
    try t.expect(driver.active_control == null and driver.control_begin_attempts == driver.control_end_attempts);
    try t.expectEqual(calls.control_calls, driver.control_operations);
    try t.expectEqual(calls.worker_calls + calls.unmapped_workers, driver.bootstrap.worker_operation);
    try t.expectEqual(calls.worker_calls, fixture.mapped_result_attempts);
    try t.expectEqual(calls.unmapped_workers, fixture.unmapped_result_attempts);
    try t.expectError(error.InvalidState, driver.beginControl(calls.next(), .finalization));
    try t.expectError(error.InvalidState, driver.finalizeObserved(actual_capability));
    try driver.joinAfterDestroyed();
    try t.expect(!fixture.control_lane.collector.incomplete() and !fixture.worker_lane.incomplete());
}

test "joined poisoned Control span still ends after real never-started empty free" {
    const bytes = try compiledBank();
    defer a.free(bytes);
    const fixture = try JoinedFixture.create(bytes, .{}, false, false);
    defer fixture.finish() catch @panic("mapped empty lifetime retained custody");
    const driver = &fixture.driver;
    var calls: MappedLifecycle = .{ .fixture = fixture };
    try calls.control(Owner.shutdown, .{fixture.run.owner});
    for (0..2) |_| try calls.control(f.runtime.Run.pump, .{fixture.run});
    const mapping = try driver.beginControl(calls.next(), .finalization);
    calls.control_calls += 1;
    // Explicit sticky source invalidation is independent from wrapper custody.
    // This is an observer-failure test, not a successful complete lane proof.
    fixture.control_lane.collector.invalidateSource();
    const report = try driver.destroyEmptyObserved(fixture.token);
    try t.expect(!driver.owner_alive and driver.last_boundary.?.control_torn_down == null);
    try t.expectEqualDeep(report, driver.last_boundary.?.report.?);
    try driver.endControl(mapping, false);
    try t.expectEqual(calls.control_calls, driver.control_begin_attempts);
    try t.expectEqual(calls.control_calls, driver.control_end_attempts);
    try t.expectError(error.InvalidState, driver.endControl(mapping, false));
    try t.expectError(error.InvalidState, driver.destroyEmptyObserved(fixture.token));
    try driver.stopAndJoinEmpty();
    try t.expect(driver.joined and driver.thread == null and fixture.control_lane.collector.incomplete());
}

const JoinedTickProbe = struct {
    fixture: *JoinedFixture,
    mapping: ?Driver.Mapping = null,
    begins: usize = 0,
    ends: usize = 0,
    rejections: usize = 0,
    bad: bool = false,
    foreign_calls: usize = 0,
    fn sink(self: *JoinedTickProbe) f.rt.ControlRuntime.LiveAcceptanceSinkV1 {
        return .{ .context = self, .emit = acceptance, .event = event };
    }
    fn acceptance(_: *anyopaque, _: *const f.rt.streaming.stream.LiveAcceptanceAttemptV1, _: u64) void {}
    fn reject(self: *JoinedTickProbe, comptime method: anytype, args: anytype) void {
        if (@call(.auto, method, args)) |_| {
            self.bad = true;
        } else |err| {
            if (err != error.InvalidState) self.bad = true else self.rejections += 1;
        }
    }
    fn event(raw: *anyopaque, value: f.rt.ControlRuntime.LiveTickEventV1) void {
        const self: *JoinedTickProbe = @ptrCast(@alignCast(raw));
        if (value == .end) self.ends += 1;
        if (value != .begin) return;
        self.begins += 1;
        const driver = &self.fixture.driver;
        const request_value = driver.tick_request orelse {
            self.bad = true;
            return;
        };
        const mapping = self.mapping orelse {
            self.bad = true;
            return;
        };
        const before = self.fixture.run.control.stream_control_tick;
        const next = self.fixture.run.control.tick_v1.next;
        // Actual engine callback: none of these calls may end the synchronous
        // borrow, reenter the engine, or consume another invocation.
        self.reject(Driver.endControl, .{ driver, mapping, false });
        self.reject(Binding.Session.endTick, .{ &driver.session, request_value, true });
        self.reject(Driver.tick, .{ driver, mapping, request_value.mode, request_value.limit, request_value.sink });
        self.reject(Binding.tick, .{ self.fixture.run.owner, request_value });
        self.reject(f.rt.ControlRuntime.JoinedTickTests.call, .{ self.fixture.run.control, self.fixture.run.owner, request_value });
        if (!driver.tick_in_progress or !driver.session.tick_executing or driver.active_control == null or
            self.fixture.run.control.stream_control_tick != before or self.fixture.run.control.tick_v1.next != next) self.bad = true;
    }
    fn foreignTick(_: *anyopaque, _: Owner.TickStage) void {}
    fn foreignAvailability(raw: *anyopaque, _: f.rt.streaming.stream.AvailabilityStage, _: u64) void {
        const self: *JoinedTickProbe = @ptrCast(@alignCast(raw));
        self.foreign_calls += 1;
    }
};

fn mappedJoinedTick(calls: *MappedLifecycle, mode: Binding.TickMode, probe: ?*JoinedTickProbe) !Owner.LiveControlTickOutcomeV1 {
    const driver = &calls.fixture.driver;
    const sink = if (probe) |value| value.sink() else null;
    const mapping = try driver.beginTick(calls.next(), mode, f.rt.max_control_drain, sink);
    calls.control_calls += 1;
    if (probe) |value| value.mapping = mapping;
    var failed = true;
    defer {
        driver.endControl(mapping, failed) catch @panic("joined actual tick end retained custody");
        MappedLifecycle.drain(&calls.fixture.control_lane.collector, mapping) catch @panic("joined actual tick evidence failed");
    }
    const result = try driver.tick(mapping, mode, f.rt.max_control_drain, sink);
    failed = false;
    return result;
}

fn finishJoinedTick(calls: *MappedLifecycle) !void {
    const fixture = calls.fixture;
    const driver = &fixture.driver;
    if (driver.owner_alive) {
        // A failed assertion can leave an issued but returned invocation. End
        // that exact span as failed before real cleanup; never clear an executing call.
        if (driver.active_control) |mapping| {
            try driver.endControl(mapping, true);
            try MappedLifecycle.drain(&fixture.control_lane.collector, mapping);
        }
        if (!fixture.run.owner.shutdown_requested.load(.acquire)) try calls.control(Owner.shutdown, .{fixture.run.owner});
        if (!fixture.run.owner.control_torn_down and !driver.session.blocked()) {
            for (0..2) |_| {
                if (fixture.run.owner.live_chronology_frontier != null) {
                    _ = try mappedJoinedTick(calls, .cleanup, null);
                } else try calls.control(f.runtime.Run.pump, .{fixture.run});
            }
        }
        for (0..f.resource_count + 4) |_| {
            const outcome = calls.prepare() catch |err| {
                if (err != error.DrainPending) return err;
                const boundary = driver.last_boundary orelse return error.MissingActualBoundary;
                try driver.resumePending();
                _ = try calls.worker();
                if (boundary.control_torn_down == false) {
                    if (fixture.run.owner.live_chronology_frontier != null) {
                        _ = try mappedJoinedTick(calls, .cleanup, null);
                    } else try calls.control(f.runtime.Run.pump, .{fixture.run});
                }
                continue;
            };
            if (outcome != .ready_for_final_free) return error.UnexpectedEarlyFree;
            _ = try calls.final(outcome.ready_for_final_free);
            break;
        }
        if (driver.owner_alive) return error.JoinedTickCleanupBudget;
    }
    try fixture.finish(); // actual join and Host/provider storage release
}

test "joined actual chronology tick consumes exact owner and Control stages and retains its sink until return" {
    const bytes = try compiledBank();
    defer a.free(bytes);
    var hooks: JoinedHookProbe = .{};
    try hooks.init();
    const fixture = try JoinedFixture.createConfigured(bytes, .{}, false, true, null, &hooks);
    var calls: MappedLifecycle = .{ .fixture = fixture };
    defer finishJoinedTick(&calls) catch @panic("joined tick cleanup retained actual custody");
    const driver = &fixture.driver;
    const ticket = try calls.control(Owner.loadBankWithSources, .{ fixture.run.owner, bytes, fixture.provider.provider() });
    fixture.ticket = ticket;
    try t.expect(try calls.worker());
    const loaded = try calls.control(Owner.pollLoad, .{ fixture.run.owner, ticket });
    try t.expect(loaded == .ready);
    fixture.run.bank = loaded.ready.bank;
    try calls.control(Owner.acknowledgeLoad, .{ fixture.run.owner, ticket });
    fixture.ticket = null;
    const before = fixture.run.control.stream_control_tick;
    try t.expectError(error.InvalidMode, fixture.run.owner.controlTickLiveChronologyV1(f.rt.max_control_drain, null));
    const premature = try driver.beginTick(calls.next(), .cleanup, f.rt.max_control_drain, null);
    calls.control_calls += 1;
    try t.expectError(error.InvalidMode, driver.tick(premature, .cleanup, f.rt.max_control_drain, null));
    try driver.endControl(premature, true);
    try MappedLifecycle.drain(&fixture.control_lane.collector, premature);
    try t.expectEqual(before, fixture.run.control.stream_control_tick);
    var probe: JoinedTickProbe = .{ .fixture = fixture };
    const mapping = try driver.beginTick(calls.next(), .playback, f.rt.max_control_drain, probe.sink());
    calls.control_calls += 1;
    probe.mapping = mapping;
    const request_value = driver.tick_request.?;
    var wrong_cancel = request_value;
    wrong_cancel.main += 1;
    try t.expectError(error.InvalidState, driver.session.endTick(wrong_cancel, true));
    try t.expectError(error.InvalidState, driver.endControl(mapping, false));
    try t.expect(driver.active_control != null and driver.session.tick_request != null);
    try t.expectError(error.InvalidState, Binding.tick(fixture.run.owner, request_value));
    try t.expectError(error.InvalidState, f.rt.ControlRuntime.JoinedTickTests.call(fixture.run.control, fixture.run.owner, request_value));
    try t.expectError(error.InvalidState, driver.tick(mapping, .cleanup, f.rt.max_control_drain, probe.sink()));
    try t.expectError(error.InvalidState, driver.tick(mapping, .playback, f.rt.max_control_drain - 1, probe.sink()));
    try t.expectError(error.InvalidState, driver.tick(mapping, .playback, f.rt.max_control_drain, null));
    try t.expectEqual(before, fixture.run.control.stream_control_tick);
    _ = try driver.tick(mapping, .playback, f.rt.max_control_drain, probe.sink());
    try t.expect(!driver.tick_in_progress and !driver.session.tick_executing);
    try t.expectError(error.InvalidState, driver.tick(mapping, .playback, f.rt.max_control_drain, probe.sink()));
    try driver.endControl(mapping, false);
    try MappedLifecycle.drain(&fixture.control_lane.collector, mapping);
    try t.expectEqual(before + 1, fixture.run.control.stream_control_tick);
    try t.expectEqual(@as(usize, 1), probe.begins);
    try t.expectEqual(@as(usize, 1), probe.ends);
    try t.expectEqual(@as(usize, 5), probe.rejections);
    try t.expect(!probe.bad and driver.tick_request == null and driver.session.tick_request == null);
    try t.expect(fixture.run.owner.live_chronology_frontier != null);

    // Foreign callback rejection consumes this invocation but reaches no engine
    // counter/effect. Restoring identity does not resurrect the consumed permit.
    const rejected = try driver.beginTick(calls.next(), .playback, f.rt.max_control_drain, null);
    calls.control_calls += 1;
    fixture.run.owner.test_tick_hook = .{ .context = &probe, .call = JoinedTickProbe.foreignTick };
    const prior = fixture.run.control.stream_control_tick;
    try t.expectError(error.InvalidMode, driver.tick(rejected, .playback, f.rt.max_control_drain, null));
    fixture.run.owner.test_tick_hook = null;
    try t.expectError(error.InvalidState, driver.tick(rejected, .playback, f.rt.max_control_drain, null));
    try driver.endControl(rejected, true);
    try MappedLifecycle.drain(&fixture.control_lane.collector, rejected);
    try t.expectEqual(prior, fixture.run.control.stream_control_tick);
    const service = fixture.run.owner.owned_streaming.?;
    const foreign = try driver.beginTick(calls.next(), .playback, f.rt.max_control_drain, null);
    calls.control_calls += 1;
    service.test_availability_hook = .{ .context = &probe, .call = JoinedTickProbe.foreignAvailability };
    try t.expectError(error.InvalidMode, driver.tick(foreign, .playback, f.rt.max_control_drain, null));
    service.test_availability_hook = null;
    try driver.endControl(foreign, true);
    try MappedLifecycle.drain(&fixture.control_lane.collector, foreign);
    try t.expectEqual(@as(usize, 0), probe.foreign_calls);
    try t.expectEqual(prior, fixture.run.control.stream_control_tick);
    try calls.control(Owner.shutdown, .{fixture.run.owner});
    try t.expectError(error.InvalidMode, fixture.run.owner.controlTickV1(f.rt.max_control_drain));
    const stopped_playback = try driver.beginTick(calls.next(), .playback, f.rt.max_control_drain, null);
    calls.control_calls += 1;
    try t.expectError(error.InvalidMode, driver.tick(stopped_playback, .playback, f.rt.max_control_drain, null));
    try driver.endControl(stopped_playback, true);
    try MappedLifecycle.drain(&fixture.control_lane.collector, stopped_playback);
    // Evidence failure remains sticky while the same actual cleanup entry and
    // its per-invocation stage/end bookkeeping continue normally.
    fixture.control_lane.collector.invalidateSource();
    _ = try mappedJoinedTick(&calls, .cleanup, &probe);
    try t.expectEqual(prior + 1, fixture.run.control.stream_control_tick);
    try t.expectEqual(@as(usize, 2), probe.begins);
    try t.expectEqual(@as(usize, 2), probe.ends);
    try t.expectEqual(@as(usize, 10), probe.rejections);
    try t.expect(!probe.bad and !hooks.lifetime_error);
    try t.expect(fixture.control_lane.collector.incomplete());
    try t.expectEqual(driver.control_begin_attempts, driver.control_end_attempts);
}

const ForeignRenderAdmission = struct {
    calls: usize = 0,
    fn call(raw: *anyopaque, _: Renderer.TestRenderAdmission) void {
        const self: *ForeignRenderAdmission = @ptrCast(@alignCast(raw));
        self.calls += 1;
    }
};

test "new passive Render binding remains foreign to current joined startup tick and finalization" {
    const bytes = try compiledBank();
    defer a.free(bytes);
    var foreign: ForeignRenderAdmission = .{};
    {
        const run = try f.runtime.Run.create(.{ .kind = .authoring, .control_driver = .integrated, .quantum_frames = 256 });
        defer run.finish() catch @panic("rejected new-hook startup retained owner custody");
        const provider = try source.Provider.create(a, bytes, .{});
        defer provider.destroy() catch @panic("rejected new-hook startup retained provider custody");
        var control_lane: f.rt.capture_order.Storage(8) = .{};
        var render_lane: f.rt.capture_order.Storage(8) = .{};
        var worker_lane: f.rt.capture_order.Storage(8) = .{};
        try control_lane.initInPlace(.control);
        try render_lane.initInPlace(.render);
        try worker_lane.initInPlace(.worker);
        const roles: f.rt.capture_order.Roles = .{ .control = &control_lane.collector, .render = &render_lane.collector, .worker = &worker_lane.collector };
        const token = try run.renderer.acquireDeviceQuiescence();
        defer run.renderer.releaseDeviceQuiescence(token) catch unreachable;
        var driver: Driver = .{};
        run.renderer.test_render_admission_hook = .{ .context = &foreign, .call = ForeignRenderAdmission.call };
        defer run.renderer.test_render_admission_hook = null;
        try t.expectError(error.InvalidState, driver.initJoined(run.owner, roles, bytes, provider.provider(), token, null));
        try t.expect(!driver.registered and driver.session.phase.load(.acquire) == .empty);
        try t.expect(run.owner.test_finalization == null and run.owner.test_live_bootstrap == null);
        try t.expect(roles.pristine());
    }
    var hooks: JoinedHookProbe = .{};
    try hooks.init();
    const fixture = try JoinedFixture.createConfigured(bytes, .{}, false, true, null, &hooks);
    defer fixture.finish() catch @panic("new-hook rejected lifetime retained actual custody");
    try fixture.load(bytes);
    fixture.probe_published_identity = true;
    _ = try fixture.step();
    try t.expectEqual(@as(usize, 1), fixture.published_identity_checks);
    try t.expect(!fixture.bad_result_order);
    const driver = &fixture.driver;
    const mapping = try driver.beginTick(1, .playback, f.rt.max_control_drain, null);
    const before = fixture.run.control.stream_control_tick;
    fixture.run.renderer.test_render_admission_hook = .{ .context = &foreign, .call = ForeignRenderAdmission.call };
    var foreign_installed = true;
    defer {
        if (foreign_installed and driver.owner_alive) fixture.run.renderer.test_render_admission_hook = null;
    }
    try t.expectError(error.InvalidMode, driver.tick(mapping, .playback, f.rt.max_control_drain, null));
    try t.expectEqual(before, fixture.run.control.stream_control_tick);
    fixture.run.renderer.test_render_admission_hook = null;
    foreign_installed = false;
    try driver.endControl(mapping, true);
    const capability = try fixture.boundary();
    fixture.run.renderer.test_render_admission_hook = .{ .context = &foreign, .call = ForeignRenderAdmission.call };
    foreign_installed = true;
    try t.expectError(error.DrainPending, driver.finalize(capability));
    try t.expect(!driver.gate.stopped.load(.acquire) and driver.owner_alive);
    try t.expectEqual(.issued, driver.session.phase.load(.acquire));
    try t.expect(std.meta.eql(capability, driver.session.capability.?));
    fixture.run.renderer.test_render_admission_hook = null;
    foreign_installed = false;
    _ = try driver.finalize(capability);
    try driver.joinAfterDestroyed();
    try t.expectEqual(@as(usize, 0), foreign.calls);
}

// This fixed serialized fixture verifies actual reached typed fields and exact
// cleanup identity. It is deliberately not the independent Host consumer.
const NativeProbe = struct {
    const readiness = f.rt.streaming.stream.readiness_observation;
    const witness = f.rt.readiness_witness;
    const scheduler = f.rt.scheduler;
    const Query = struct {
        key: readiness.QueryKey,
        read: readiness.QueryRead,
        output: ?struct { position: trace.schema.Position, snapshot: trace.schema.readiness.Observation } = null,
    };
    const ControlFact = union(enum) {
        query: Query,
        acquisition: witness.Acquisition,
        reconciliation: witness.Reconciliation,
        invalidation: scheduler.render_observation.InvalidationPublication,
        supply: readiness.SupplyRead,
        throughput: readiness.ThroughputFold,
        lifecycle: readiness.LifecycleRead,
        scheduler: scheduler.ControlObservation,
        publication: scheduler.CausalPublication,
        source_final: f.rt.GroupSourceFinal,
    };
    control: [256]ControlFact = undefined,
    control_len: usize = 0,
    worker: [256]f.rt.streaming.stream.WorkerFact = undefined,
    worker_len: usize = 0,
    progress: ?scheduler.CausalProgress = null,
    terminal: ?f.rt.music_group.Terminal = null,
    admission: ?Renderer.TestRenderAdmission = null,
    query: Query = undefined,
    acquisition: witness.Acquisition = undefined,
    reconciliation: witness.Reconciliation = undefined,
    invalidation: scheduler.render_observation.InvalidationPublication = .{},
    supply: readiness.SupplyRead = undefined,
    active: enum { none, query, acquisition, reconciliation, invalidation, supply } = .none,
    attempt: u64 = 0,
    lost: bool = false,
    suppress_scratch: bool = false,
    begins: usize = 0,
    finishes: usize = 0,
    fn from(raw: *anyopaque) *NativeProbe {
        return @ptrCast(@alignCast(raw));
    }
    fn append(self: *NativeProbe, value: ControlFact) void {
        if (self.control_len == self.control.len) {
            self.lost = true;
            return;
        }
        self.control[self.control_len] = value;
        self.control_len += 1;
    }
    fn begin(self: *NativeProbe, kind: @FieldType(NativeProbe, "active")) bool {
        self.begins += 1;
        self.attempt +|= 1;
        if (self.active != .none or self.suppress_scratch) {
            self.lost = true;
            return false;
        }
        self.active = kind;
        return true;
    }
    fn finish(self: *NativeProbe, kind: @FieldType(NativeProbe, "active"), value: ControlFact) u64 {
        if (self.active != kind) {
            self.lost = true;
            return 0;
        }
        self.append(value);
        self.active = .none;
        self.finishes += 1;
        return self.attempt;
    }
    fn beginQuery(raw: *anyopaque, key: readiness.QueryKey) ?*readiness.QueryRead {
        const self = from(raw);
        if (!self.begin(.query)) return null;
        self.query = .{ .key = key, .read = .{} };
        return &self.query.read;
    }
    fn finishQuery(raw: *anyopaque, input: ?*const trace.Input) void {
        const self = from(raw);
        if (input) |value| {
            if (value.payload == .readiness_snapshot) {
                self.query.output = .{ .position = value.position, .snapshot = value.payload.readiness_snapshot };
            } else self.lost = true;
        }
        _ = self.finish(.query, .{ .query = self.query });
    }
    fn beginAcquisition(raw: *anyopaque, kind: witness.AcquisitionKind, handle: scheduler.Handle, cursor: u16) ?*witness.Acquisition {
        const self = from(raw);
        if (!self.begin(.acquisition)) return null;
        self.acquisition = .{ .kind = kind, .handle = handle, .cursor_before = cursor, .cursor_after = cursor };
        return &self.acquisition;
    }
    fn finishAcquisition(raw: *anyopaque) void {
        const self = from(raw);
        _ = self.finish(.acquisition, .{ .acquisition = self.acquisition });
    }
    fn beginReconciliation(raw: *anyopaque, kind: witness.ReconciliationKind) ?*witness.Reconciliation {
        const self = from(raw);
        if (!self.begin(.reconciliation)) return null;
        self.reconciliation = .{ .kind = kind };
        return &self.reconciliation;
    }
    fn finishReconciliation(raw: *anyopaque) u64 {
        const self = from(raw);
        return self.finish(.reconciliation, .{ .reconciliation = self.reconciliation });
    }
    fn beginInvalidation(raw: *anyopaque) ?*scheduler.render_observation.InvalidationPublication {
        const self = from(raw);
        if (!self.begin(.invalidation)) return null;
        self.invalidation = .{};
        return &self.invalidation;
    }
    fn finishInvalidation(raw: *anyopaque) void {
        const self = from(raw);
        _ = self.finish(.invalidation, .{ .invalidation = self.invalidation });
    }
    fn beginSupply(raw: *anyopaque, kind: readiness.SupplyKind, _: f.rt.streaming.Handle, _: ?u64, parent: u64) ?*readiness.SupplyRead {
        const self = from(raw);
        if (!self.begin(.supply)) return null;
        self.supply = .{ .kind = kind, .parent_attempt = parent };
        return &self.supply;
    }
    fn finishSupply(raw: *anyopaque) u64 {
        const self = from(raw);
        return self.finish(.supply, .{ .supply = self.supply });
    }
    fn throughput(raw: *anyopaque, value: readiness.ThroughputFold) void {
        from(raw).append(.{ .throughput = value });
    }
    fn lifecycle(raw: *anyopaque, value: readiness.LifecycleRead) u64 {
        const self = from(raw);
        self.attempt +|= 1;
        self.append(.{ .lifecycle = value });
        return self.attempt;
    }
    fn schedulerControl(raw: *anyopaque, value: scheduler.ControlObservation) void {
        from(raw).append(.{ .scheduler = value });
    }
    fn publication(raw: *anyopaque, value: scheduler.CausalPublication) void {
        from(raw).append(.{ .publication = value });
    }
    fn sourceFinal(raw: *anyopaque, value: f.rt.GroupSourceFinal) void {
        from(raw).append(.{ .source_final = value });
    }
    fn workerFact(raw: *anyopaque, value: f.rt.streaming.stream.WorkerFact) void {
        const self = from(raw);
        if (self.worker_len == self.worker.len) {
            self.lost = true;
            return;
        }
        self.worker[self.worker_len] = value;
        self.worker_len += 1;
    }
    fn progressFact(raw: *anyopaque, value: scheduler.CausalProgress) void {
        from(raw).progress = value;
    }
    fn terminalFact(raw: *anyopaque, value: f.rt.music_group.Terminal) void {
        from(raw).terminal = value;
    }
    fn admissionFact(raw: *anyopaque, value: Renderer.TestRenderAdmission) void {
        from(raw).admission = value;
    }
    fn hooks(self: *NativeProbe) Binding.NativeHooks {
        return .{
            .worker = .{ .context = self, .emit = workerFact },
            .supply = .{ .context = self, .begin = beginSupply, .finish = finishSupply, .throughput = throughput },
            .lifecycle = .{ .context = self, .emit = lifecycle },
            .scheduler_control = .{ .context = self, .emit = schedulerControl },
            .publication = .{ .context = self, .emit = publication },
            .progress = .{ .context = self, .emit = progressFact },
            .terminal = .{ .context = self, .emit = terminalFact },
            .source_final = .{ .context = self, .emit = sourceFinal },
            .admission = .{ .context = self, .call = admissionFact },
            .control_facts = .{ .context = self, .begin_query = beginQuery, .finish_query = finishQuery, .begin_acquisition = beginAcquisition, .finish_acquisition = finishAcquisition, .begin_reconciliation = beginReconciliation, .finish_reconciliation = finishReconciliation, .begin_invalidation = beginInvalidation, .finish_invalidation = finishInvalidation },
        };
    }
    fn sawActualControl(self: *const NativeProbe) !void {
        var acquisition_seen = false;
        var reconciliation_seen = false;
        var scheduler_seen = false;
        for (self.control[0..self.control_len]) |record| switch (record) {
            .acquisition => |value| if (value.kind == .collect_frame) {
                try t.expect(value.reached and value.returned and value.observed == 0);
                acquisition_seen = true;
            },
            .reconciliation => |value| if (value.kind == .terminal_scan) {
                try t.expect(value.scanned != 0);
                reconciliation_seen = true;
            },
            .scheduler => {
                scheduler_seen = true;
            },
            else => {},
        };
        try t.expect(acquisition_seen and reconciliation_seen and scheduler_seen);
    }
};

test "native owned facts retain actual Control reads and all callback identities through sealed retry" {
    const bytes = try compiledBank();
    defer a.free(bytes);
    const native = try a.create(NativeProbe);
    defer a.destroy(native);
    native.* = .{};
    var probe: JoinedHookProbe = .{ .native = native };
    try probe.init();
    const fixture = try JoinedFixture.createConfigured(bytes, .{ .fail_close_call = 1 }, false, true, null, &probe);
    defer fixture.finish() catch @panic("native inventory cleanup retained custody");
    try fixture.load(bytes);
    const owner = fixture.run.owner;
    const service = owner.owned_streaming.?;
    try t.expectError(error.InvalidMode, owner.validateLiveTickModeV1());
    try t.expect(service.public_causal_worker_sink.?.context == @as(*anyopaque, @ptrCast(native)));
    try t.expect(owner.group_events.order_control.?.generation == owner.group_events.reset_epoch.load(.acquire));
    _ = try fixture.step();
    try t.expect(native.worker_len != 0);
    // The actual empty Service scan copied only safe metadata for a free slot.
    const first = native.worker[0];
    try t.expect(first == .scan and first.scan.index == 0 and first.scan.state == .free);
    const capability = try fixture.boundary();
    try native.sawActualControl();
    try t.expect(native.begins != 0 and native.finishes != 0 and native.active == .none);
    try t.expectEqual(@as(usize, 1), fixture.close_failures);
    const control = fixture.run.control;
    const renderer = fixture.run.renderer;
    const foreign: *anyopaque = &probe;
    // Every typed identity is exact, not merely installed/non-null. Restore
    // each foreign context before the next attempt; none may partially clear.
    inline for (.{ "public_causal_worker_sink", "readiness_supply_sink", "readiness_lifecycle_sink" }) |field| {
        const saved = @field(service, field).?;
        @field(service, field).?.context = foreign;
        try t.expectError(error.InvalidState, fixture.driver.finalize(capability));
        try t.expect(!fixture.driver.gate.stopped.load(.acquire) and service.prerequisite_order != null);
        @field(service, field) = saved;
    }
    inline for (.{ "control_sink", "public_causal_publication_sink", "public_causal_progress_sink" }) |field| {
        const saved = @field(control.scheduled, field).?;
        @field(control.scheduled, field).?.context = foreign;
        try t.expectError(error.InvalidState, fixture.driver.finalize(capability));
        try t.expect(!fixture.driver.gate.stopped.load(.acquire) and control.prerequisite_order != null);
        @field(control.scheduled, field) = saved;
    }
    inline for (.{ "public_causal_group_terminal_sink", "public_causal_group_source_final_sink", "test_owned_control_facts" }) |field| {
        const saved = @field(control, field).?;
        @field(control, field).?.context = foreign;
        try t.expectError(error.InvalidState, fixture.driver.finalize(capability));
        try t.expect(!fixture.driver.gate.stopped.load(.acquire) and owner.group_events.order_render != null);
        @field(control, field) = saved;
    }
    const saved_native = fixture.driver.bootstrap.hooks.?.native;
    fixture.driver.bootstrap.hooks.?.native = null;
    try t.expectError(error.InvalidState, fixture.driver.finalize(capability));
    fixture.driver.bootstrap.hooks.?.native = saved_native;
    var foreign_events: f.rt.MusicGroupTrace = .{};
    fixture.driver.bootstrap.native_events = &foreign_events;
    try t.expectError(error.InvalidState, fixture.driver.finalize(capability));
    fixture.driver.bootstrap.native_events = &owner.group_events;
    try t.expect(!fixture.driver.gate.stopped.load(.acquire) and owner.group_events.order_render != null);
    const saved_admission = renderer.test_render_admission_hook.?;
    renderer.test_render_admission_hook.?.context = foreign;
    try t.expectError(error.InvalidState, fixture.driver.finalize(capability));
    renderer.test_render_admission_hook = saved_admission;
    fixture.driver.seal_fault = .after_store;
    try t.expectError(error.TestAfterSeal, fixture.driver.finalize(capability));
    try t.expect(control.test_owned_control_facts != null and service.readiness_lifecycle_sink != null);
    fixture.driver.fail_after_borrow_end_once = true;
    try t.expectError(error.TestAfterBorrowEnd, fixture.driver.finalize(capability));
    try t.expect(control.prerequisite_order == null and control.test_owned_control_facts == null and renderer.test_render_admission_hook == null);
    try t.expect(service.readiness_supply_sink == null and service.readiness_lifecycle_sink == null and service.public_causal_worker_sink == null);
    try t.expect(owner.group_events.order_control == null and owner.group_events.order_render == null);
    try t.expect(fixture.driver.bootstrap.native_ended);
    _ = try fixture.driver.finalize(capability);
    try fixture.driver.joinAfterDestroyed();
}

test "native owned empty cleanup clears embedded queue before free despite evidence loss" {
    const bytes = try compiledBank();
    defer a.free(bytes);
    inline for (.{ false, true }) |started| {
        const native = try a.create(NativeProbe);
        defer a.destroy(native);
        native.* = .{ .suppress_scratch = true };
        var probe: JoinedHookProbe = .{ .native = native };
        try probe.init();
        const fixture = try JoinedFixture.createConfigured(bytes, .{ .fail_open_call = 2 }, true, started, null, &probe);
        defer fixture.finish() catch @panic("native empty cleanup retained custody");
        if (started) {
            fixture.ticket = try fixture.run.owner.loadBankWithSources(bytes, fixture.provider.provider());
            _ = try fixture.step();
        }
        try fixture.empty();
        try t.expect(!fixture.driver.owner_alive and fixture.driver.bootstrap.native_ended);
        try t.expect(fixture.run.control.test_owned_control_facts == null and fixture.run.renderer.test_render_admission_hook == null);
        try t.expect(native.lost and native.begins != 0 and native.finishes == 0);
        // Surviving foreign bindings and corrupted receipts reject before
        // stop/clear. The actual owner and embedded group queue are already gone.
        const actual_receipt = fixture.driver.session.empty_receipt.?;
        fixture.run.control.test_owned_control_facts = native.hooks().control_facts;
        try t.expectError(error.InvalidState, fixture.driver.stopAndJoinEmpty());
        try t.expect(fixture.run.control.test_owned_control_facts != null and !fixture.driver.joined and !fixture.driver.gate.stopped.load(.acquire));
        fixture.run.control.test_owned_control_facts = null;
        fixture.driver.session.empty_receipt.?.report.sample_leases += 1;
        try t.expectError(error.InvalidState, fixture.driver.stopAndJoinEmpty());
        fixture.driver.session.empty_receipt = actual_receipt;
        if (started) {
            fixture.driver.session.empty_receipt.?.park.?.sequence += 1;
        } else {
            fixture.driver.session.empty_receipt.?.park = .{ .host = fixture.driver.session.adapter.?.identity, .sequence = 1 };
        }
        try t.expectError(error.InvalidState, fixture.driver.stopAndJoinEmpty());
        fixture.driver.session.empty_receipt = actual_receipt;
        const actual_address = fixture.driver.session.address;
        fixture.driver.session.address = null;
        try t.expectError(error.InvalidState, fixture.driver.stopAndJoinEmpty());
        fixture.driver.session.address = actual_address;
        try t.expect(!fixture.driver.joined and !fixture.driver.gate.stopped.load(.acquire));
        try t.expect(std.meta.eql(fixture.driver.session.empty_receipt.?, actual_receipt));
        fixture.driver.fail_empty_stop_once = true;
        try t.expectError(error.TestEmptyStop, fixture.driver.stopAndJoinEmpty());
        try fixture.driver.stopAndJoinEmpty();
        // Existing post-free clear is idempotent and cannot follow the embedded
        // queue pointer now that the real owner allocation is gone.
        fixture.driver.bootstrap.clearControlHooks();
        try t.expect(fixture.driver.joined);
    }
}

test "native owned precommit rejects a foreign Control table without installing any borrower" {
    const bytes = try compiledBank();
    defer a.free(bytes);
    const native = try a.create(NativeProbe);
    defer a.destroy(native);
    native.* = .{};
    var probe: JoinedHookProbe = .{ .native = native };
    try probe.init();
    const run = try f.runtime.Run.create(.{ .kind = .authoring, .control_driver = .integrated, .quantum_frames = 256 });
    defer run.finish() catch @panic("native precommit ordinary cleanup retained custody");
    const provider = try source.Provider.create(a, bytes, .{});
    defer provider.destroy() catch @panic("native precommit provider cleanup retained custody");
    var control: f.rt.capture_order.Storage(8) = .{};
    var render: f.rt.capture_order.Storage(8) = .{};
    var worker: f.rt.capture_order.Storage(8) = .{};
    try control.initInPlace(.control);
    try render.initInPlace(.render);
    try worker.initInPlace(.worker);
    const roles: f.rt.capture_order.Roles = .{ .control = &control.collector, .render = &render.collector, .worker = &worker.collector };
    const token = try run.renderer.acquireDeviceQuiescence();
    defer run.renderer.releaseDeviceQuiescence(token) catch @panic("native precommit token retained");
    run.control.test_owned_control_facts = native.hooks().control_facts;
    defer {
        run.control.test_owned_control_facts = null;
    }
    var driver: Driver = .{};
    try t.expectError(error.InvalidState, driver.initJoinedHooks(run.owner, roles, bytes, provider.provider(), token, null, probe.hooks()));
    try t.expect(!driver.registered and driver.thread == null and driver.session.phase.load(.acquire) == .empty);
    try t.expect(run.owner.test_finalization == null and run.owner.test_live_bootstrap == null and probe.clock.session == null);
    try t.expect(roles.pristine() and run.owner.group_events.order_control == null and run.renderer.test_render_admission_hook == null);
    try t.expectEqual(@as(usize, 0), native.begins);
}

test "owned QueryRead copies actual Control and Live Service prefixes with null scratch isolation" {
    const bytes = try compiledBank();
    defer a.free(bytes);
    const native = try a.create(NativeProbe);
    defer a.destroy(native);
    native.* = .{};
    var probe: JoinedHookProbe = .{ .native = native };
    try probe.init();
    const fixture = try JoinedFixture.createConfigured(bytes, .{}, false, true, null, &probe);
    defer fixture.finish() catch @panic("owned query cleanup retained actual custody");
    try fixture.load(bytes);
    const service = fixture.run.owner.owned_streaming.?;
    const control = fixture.run.control;
    const handle = try service.open(try fixture.run.owner.generation.?.streamAsset(0), .{
        .generation = 1,
        .transport_epoch = 1,
        .group = 1,
        .layer = 1,
        .deadline_frame = 0,
    });
    var opened = true;
    defer {
        if (opened) service.close(handle) catch @panic("owned query retained actual stream");
    }
    // Current joined Live admission stays closed. This ordinary Control query
    // executes the same owned scratch route and its real outer frame acquires.
    const actual = try control.streamReadiness(handle, 1, 1);
    const full = native.query;
    try t.expect(native.active == .none and full.output != null);
    try t.expectEqualDeep(handle, full.key.handle);
    try t.expectEqualDeep(actual.position, full.key.position);
    try t.expectEqual(@as(u64, 1), full.key.context);
    try t.expectEqual(@as(u64, 1), full.key.control_epoch);
    try t.expectEqual(@as(u64, 0), full.key.attempt_ordinal);
    try t.expectEqualDeep(actual.payload.readiness_snapshot, full.output.?.snapshot);
    try t.expect(full.read.has(.order) and full.read.has(.outer_before) and full.read.has(.outer_after));
    try t.expect(full.read.has(.stopped_first) and full.read.has(.stopped_second));
    try t.expect(full.read.has(.pending) and full.read.has(.measurement) and full.read.has(.failure) and full.read.has(.cancel));
    try t.expect(full.read.has(.sequence_after) and full.read.representation_complete);
    try t.expectEqual(service.jobs.len, @as(usize, full.read.scanned));
    try t.expectEqualDeep(full.read.local_measurement, full.read.selected_measurement);
    try t.expectEqual(@as(u32, 0), full.read.error_code);
    try t.expectEqual(@as(u32, 0), full.read.service_error);
    for (0..full.read.scanned) |index| try t.expectEqual(.free, full.read.state(index));

    // The direct Service Live entry uses those same real local reads, with no
    // measurement source. It does not pretend this is an admitted owner tick.
    var live: ?f.rt.streaming.stream.LiveObservationDeferV1 = null;
    var live_read: NativeProbe.readiness.QueryRead = .{};
    const live_input = try service.readinessLiveObservedV1(handle, actual.position, 1, 1, &live_read, full.key, &live);
    try t.expect(live == null);
    try t.expectEqualDeep(actual, live_input);
    try t.expect(live_read.has(.pending) and live_read.has(.measurement) and live_read.has(.sequence_after));
    try t.expect(!live_read.has(.outer_before) and !live_read.has(.outer_after));
    try t.expectEqualDeep(full.read.local_measurement, live_read.selected_measurement);
    const null_live = try service.readinessLiveObservedV1(handle, actual.position, 1, 1, null, full.key, &live);
    try t.expectEqualDeep(live_input, null_live);

    const finished_before_loss = native.finishes;
    native.suppress_scratch = true;
    const without_scratch = try control.streamReadiness(handle, 1, 1);
    native.suppress_scratch = false;
    try t.expectEqualDeep(actual.payload.readiness_snapshot, without_scratch.payload.readiness_snapshot);
    try t.expect(native.lost and native.finishes == finished_before_loss and native.active == .none);

    // Cancellation is the real Service operation; the query retains its actual
    // acquired flag and genuine projection. No slot/job state is fabricated.
    try service.cancel(handle);
    _ = try control.streamReadiness(handle, 1, 1);
    try t.expect(native.query.read.has(.cancel) and native.query.read.cancel);
    try t.expect(native.query.output != null);
    try service.close(handle);
    opened = false;
    const before_failure = native.finishes;
    try t.expectError(error.InvalidState, control.streamReadiness(handle, 1, 1));
    const partial = native.query;
    try t.expectEqual(before_failure + 1, native.finishes);
    try t.expect(partial.output == null and native.active == .none);
    try t.expect(partial.read.has(.order) and partial.read.has(.outer_before));
    try t.expect(!partial.read.has(.stopped_first) and !partial.read.has(.outer_after));
    try t.expectEqual(@as(u32, @intFromError(error.StaleStream)), partial.read.service_error);
    try t.expectEqual(@as(u32, @intFromError(error.InvalidState)), partial.read.error_code);
    live_read = .{};
    try t.expectError(error.StaleStream, service.readinessLiveObservedV1(handle, actual.position, 1, 1, &live_read, full.key, &live));
    try t.expectEqual(@as(u32, @intFromError(error.StaleStream)), live_read.service_error);
    try t.expectEqual(@as(u64, 0), live_read.reached);
    try t.expect(live == null);
}

const ForeignVisibilityObserver = struct {
    calls: usize = 0,
    fn call(raw: *anyopaque, _: *const f.rt.streaming.stream.render_observation.Attempt) void {
        const self: *ForeignVisibilityObserver = @ptrCast(@alignCast(raw));
        self.calls += 1;
    }
};
test "visibility attempt observer is rejected by bootstrap joined tick and finalization guards" {
    const bytes = try compiledBank();
    defer a.free(bytes);
    var hooks: JoinedHookProbe = .{};
    try hooks.init();
    const fixture = try JoinedFixture.createConfigured(bytes, .{}, false, true, null, &hooks);
    defer fixture.finish() catch @panic("visibility guard cleanup retained custody");
    const owner = fixture.run.owner;
    const ticket = try owner.loadBankWithSources(bytes, fixture.provider.provider());
    fixture.ticket = ticket;
    try t.expect(try fixture.step());
    const candidate = fixture.driver.bootstrap.candidate.?;
    const service = fixture.driver.bootstrap.service.?;
    var foreign: ForeignVisibilityObserver = .{};
    var installed = true;
    service.test_visibility_attempt = .{ .context = &foreign, .call = ForeignVisibilityObserver.call };
    defer if (installed and fixture.driver.owner_alive) {
        service.test_visibility_attempt = null;
    };
    try t.expectError(error.InvalidState, owner.pollLoad(ticket));
    try t.expect(owner.generation == null and owner.owned_streaming == null and owner.service_custody == null and owner.control.streaming_service == null);
    try t.expect(candidate.test_live_bootstrap == &fixture.driver.bootstrap and candidate.owns_service and candidate.service_custody == null);
    try t.expectEqual(@as(usize, 0), foreign.calls);
    service.test_visibility_attempt = null;
    installed = false;
    const ready = try owner.pollLoad(ticket);
    try t.expect(ready == .ready);
    fixture.run.bank = ready.ready.bank;
    try owner.acknowledgeLoad(ticket);
    fixture.ticket = null;
    fixture.probe_published_identity = true;
    _ = try fixture.step();
    try t.expectEqual(@as(usize, 1), fixture.published_identity_checks);
    try t.expect(!fixture.bad_result_order);
    const driver = &fixture.driver;
    const mapping = try driver.beginTick(1, .playback, f.rt.max_control_drain, null);
    const before = fixture.run.control.stream_control_tick;
    service.test_visibility_attempt = .{ .context = &foreign, .call = ForeignVisibilityObserver.call };
    installed = true;
    try t.expectError(error.InvalidMode, driver.tick(mapping, .playback, f.rt.max_control_drain, null));
    try t.expectEqual(before, fixture.run.control.stream_control_tick);
    service.test_visibility_attempt = null;
    installed = false;
    try driver.endControl(mapping, true);
    const capability = try fixture.boundary();
    service.test_visibility_attempt = .{ .context = &foreign, .call = ForeignVisibilityObserver.call };
    installed = true;
    try t.expectError(error.DrainPending, driver.finalize(capability));
    try t.expect(!driver.gate.stopped.load(.acquire) and driver.owner_alive);
    try t.expectEqual(.issued, driver.session.phase.load(.acquire));
    try t.expect(std.meta.eql(capability, driver.session.capability.?));
    service.test_visibility_attempt = null;
    installed = false;
    _ = try driver.finalize(capability);
    try driver.joinAfterDestroyed();
    try t.expectEqual(@as(usize, 0), foreign.calls);
}

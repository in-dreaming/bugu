//! Serialized real-owner qualification of endpoint/PCM binding. Every observed
//! order record precedes the synchronous assembler callback that binds it.
//! This remains partial, in-memory prerequisite evidence: no complete terminal,
//! asynchronous merger, replay, sustained profile, or publication is claimed.
const std = @import("std");
const music = @import("music");
const rt = @import("bugu_audio").runtime;
const order = @import("sme-capture-order");
const example = @import("sme-public-causal-example");
const authored = @import("sme-readiness-causal-fixture");
const capture = music.CausalRecordingV1;
const t = std.testing;
const a = t.allocator;
const frames: u32 = 32;
const Lane = order.Storage(16384);
const binding = capture.OperationBinding;
const Verifier = binding.Verifier(256);

fn engine(comptime T: type, invocation: capture.Invocation(T)) !T {
    return switch (invocation) {
        .not_started => |err| err,
        .started => |value| value.engine_result,
    };
}

/// The test is the sole consumer. Each drain follows completed genuine role
/// operations; it never opens, closes, resets, or otherwise writes a producer.
const Audit = struct {
    sequence: u64 = 0,
    operation: u64 = 0,
    seals: u64 = 0,
    points: u64 = 0,
    shared_operation: bool = false,
    service_observed: bool = false,
    scheduler_observed: bool = false,
    terminal_observed: bool = false,
    queue_observed: bool = false,

    fn consume(self: *Audit, lane: *order.RoleCollector, role: order.Role, verifier: *Verifier) !void {
        var active: ?u64 = null;
        var ordinal: u64 = 0;
        var runtime_seen = false;
        var service_seen = false;
        var ring_seen = false;
        while (lane.pop()) |record| {
            // Observe the original endpoint or valueless point, never a copy
            // reconstructed from an assembled semantic record.
            try verifier.observe(record);
            self.sequence += 1;
            try t.expectEqual(role, record.role);
            try t.expectEqual(self.sequence, record.sequence);
            switch (record.kind) {
                .begin => {
                    try t.expect(active == null);
                    try t.expectEqual(self.operation + 1, record.operation);
                    active = record.operation;
                    ordinal = 1;
                    runtime_seen = false;
                    service_seen = false;
                    ring_seen = false;
                    try t.expect(record.site == null);
                },
                .point => {
                    try t.expect(active != null);
                    try t.expectEqual(active.?, record.operation);
                    ordinal += 1;
                    const site = @intFromEnum(record.site.?);
                    ring_seen = ring_seen or site < 0x20;
                    runtime_seen = runtime_seen or (site >= 0x20 and site < 0x40);
                    service_seen = service_seen or (site >= 0x40 and site < 0x80);
                    self.scheduler_observed = self.scheduler_observed or (site >= 0x80 and site <= 0x8d);
                    self.terminal_observed = self.terminal_observed or site == 0xa0;
                    self.queue_observed = self.queue_observed or (site >= 0xb0 and site <= 0xb3);
                    self.service_observed = self.service_observed or service_seen;
                    self.points += 1;
                },
                .end => {
                    try t.expect(active != null);
                    try t.expectEqual(active.?, record.operation);
                    ordinal += 1;
                    try t.expectEqual(ordinal, record.point_count);
                    try t.expectEqual(@as(u32, 0), record.result_code);
                    try t.expect(record.site == null);
                    self.operation = active.?;
                    self.seals += 1;
                    self.shared_operation = self.shared_operation or (runtime_seen and service_seen and ring_seen);
                    active = null;
                },
            }
            try t.expectEqual(ordinal, record.point_ordinal);
        }
        try t.expect(active == null);
        try t.expectEqual(order.Failure.none, lane.failureValue());
    }
};

const Host = struct {
    runtime: *example.Runtime,
    session: capture.Session,
    control: Lane = .{},
    render: Lane = .{},
    worker: Lane = .{},
    audits: [3]Audit = .{ .{}, .{}, .{} },
    // Host is heap-pinned for the complete genuine driver/assembler lifetime.
    verifier: Verifier = .{},
    bindings: capture.OperationBindingStorage = .{},
    bound_begins: [3]u64 = .{ 0, 0, 0 },
    bound_ends: [3]u64 = .{ 0, 0, 0 },
    pcm_callbacks: u64 = 0,
    bound_pcm: u64 = 0,
    reject_first_pcm: bool = false,
    rejected_pcm: bool = false,
    sink_rejection: ?anyerror = null,
    final_drain_control_ordinal: ?u64 = null,
    final_drain_bound_endpoints: u8 = 0,
    worker_command: std.atomic.Value(u8) = .init(0),
    render_command: std.atomic.Value(u8) = .init(0),
    worker_result: capture.Invocation(bool) = .{ .not_started = error.NotCalled },
    render_result: capture.Invocation(void) = .{ .not_started = error.NotCalled },
    render_frames: u32 = frames,
    output: [frames * 2]f32 = undefined,
    stop_submitted: bool = false,
    executed: usize = 0,
    bound_rings: usize = 0,
    check_evidence: bool = true,
    // One lifetime allowance, shared by load/admission, normal operation and
    // failure cleanup. No helper or retry replenishes this Host-owned budget.
    wait_steps_remaining: usize = 2_000_000,

    fn sink(self: *Host) binding.Sink {
        return .{ .context = self, .on_fact = acceptBoundFact };
    }
    fn acceptBoundFact(raw: *anyopaque, fact: binding.BoundFact) anyerror!void {
        const self: *Host = @ptrCast(@alignCast(raw));
        if (!self.check_evidence) return;
        try t.expect(self.bindings.attached);
        try t.expect(self.session.storage.control_lane.endpoint_cells.?.ptr == self.bindings.control[0..].ptr);
        try t.expect(self.session.storage.worker_lane.endpoint_cells.?.ptr == self.bindings.worker[0..].ptr);
        switch (fact) {
            .operation => |operation| {
                if (self.final_drain_control_ordinal) |ordinal| {
                    if (operation.receipt.role == .control and operation.receipt.operation == ordinal) {
                        // This last real tick is intentionally assembled only
                        // inside closeJoined, after live order hooks detach but
                        // while its same-cell metadata is still attached.
                        try t.expect(self.session.render_driver.joined and self.session.worker_driver.joined);
                        try t.expect(self.runtime.control.prerequisite_order == null and self.runtime.renderer.prerequisite_order == null);
                        self.final_drain_bound_endpoints += 1;
                    }
                }
                try self.verifier.bind(fact);
                const index = @intFromEnum(operation.receipt.role);
                switch (operation.receipt.kind) {
                    .begin => self.bound_begins[index] += 1,
                    .end => self.bound_ends[index] += 1,
                    .point => return error.UnexpectedBoundPoint,
                }
            },
            .pcm => |pcm| {
                self.pcm_callbacks += 1;
                // This synchronous callback is the entire sample borrow. The
                // serialized Render ACK establishes the unchanged output here.
                try t.expectEqual(@as(usize, pcm.value.frames) * pcm.value.channels, pcm.samples.len);
                try t.expect(std.mem.eql(u8, std.mem.sliceAsBytes(pcm.samples), std.mem.sliceAsBytes(self.output[0..pcm.samples.len])));
                if (self.reject_first_pcm and !self.rejected_pcm) {
                    self.rejected_pcm = true;
                    var corrupted = fact;
                    // Only the consumer's copied receipt is changed. The
                    // actual lane records, engine result and samples survive.
                    corrupted.pcm.begin_receipt.sequence += 1;
                    self.verifier.bind(corrupted) catch |err| {
                        self.sink_rejection = err;
                        return err;
                    };
                    return error.CorruptedPcmReceiptAccepted;
                }
                try self.verifier.bind(fact);
                self.bound_pcm += 1;
            },
        }
    }
    fn roles(self: *Host) order.Roles {
        return .{ .control = &self.control.collector, .render = &self.render.collector, .worker = &self.worker.collector };
    }
    fn workerMain(driver: *capture.WorkerDriver, raw: *anyopaque) void {
        const self: *Host = @ptrCast(@alignCast(raw));
        while (driver.keepRunning()) {
            if (self.worker_command.load(.acquire) == 1) {
                self.worker_result = driver.workerOne();
                self.worker_command.store(2, .release);
            } else std.Thread.yield() catch {};
        }
    }
    fn renderMain(driver: *capture.RenderDriver, raw: *anyopaque) void {
        const self: *Host = @ptrCast(@alignCast(raw));
        while (driver.keepRunning()) {
            if (self.render_command.load(.acquire) == 1) {
                self.render_result = driver.render(self.output[0 .. @as(usize, self.render_frames) * 2], self.render_frames);
                self.render_command.store(2, .release);
            } else std.Thread.yield() catch {};
        }
    }
    fn chargeWait(self: *Host) !void {
        if (self.wait_steps_remaining == 0) return error.DriverDidNotReturn;
        self.wait_steps_remaining -= 1;
    }
    fn wait(self: *Host, command: *std.atomic.Value(u8)) !void {
        while (self.wait_steps_remaining != 0) {
            try self.chargeWait();
            if (command.load(.acquire) == 2) return;
            std.Thread.yield() catch {};
        }
        return error.DriverDidNotReturn;
    }
    fn workerOne(self: *Host) !bool {
        if (self.wait_steps_remaining == 0) return error.DriverDidNotReturn;
        self.worker_command.store(1, .release);
        try self.wait(&self.worker_command);
        defer self.worker_command.store(0, .release);
        return engine(bool, self.worker_result);
    }
    fn renderOne(self: *Host, count: u32) !capture.Invocation(void) {
        if (count > frames) return error.InvalidArgument;
        if (self.wait_steps_remaining == 0) return error.DriverDidNotReturn;
        self.render_frames = count;
        self.render_command.store(1, .release);
        try self.wait(&self.render_command);
        defer self.render_command.store(0, .release);
        return self.render_result;
    }
    fn observeOrder(self: *Host) !void {
        if (self.check_evidence) {
            try self.audits[0].consume(&self.control.collector, .control, &self.verifier);
            try self.audits[1].consume(&self.render.collector, .render, &self.verifier);
            try self.audits[2].consume(&self.worker.collector, .worker, &self.verifier);
        } else {
            // A failed evidence assertion must not suppress genuine cleanup.
            while (self.control.collector.pop() != null) {}
            while (self.render.collector.pop() != null) {}
            while (self.worker.collector.pop() != null) {}
        }
    }
    fn consume(self: *Host) !void {
        try self.observeOrder();
        _ = try self.session.serviceAssembler(4096);
    }
    fn collect(self: *Host) !void {
        for (0..rt.max_control_drain + 1) |_| {
            const receipt = (try engine(?music.MusicRuntimeReceiptV1, self.session.pollReceipt())) orelse break;
            if (receipt.event == .terminal and receipt.event.terminal == .executed) self.executed += 1;
        } else return error.ReceiptsDidNotDrain;
        for (0..rt.max_control_drain + 1) |_| {
            if (try engine(?music.PhaseReceipt, self.session.pollPhaseReceipt()) == null) break;
        } else return error.PhaseReceiptsDidNotDrain;
        try self.consume();
    }
    fn checkBindings(self: *Host) !void {
        try t.expect(self.bindings.address == &self.bindings);
        try t.expect(self.bindings.used and self.bindings.attached);
        try t.expect(self.session.operation_bindings == &self.bindings);
        try t.expect(self.session.storage.control_lane.endpoint_cells.?.ptr == self.bindings.control[0..].ptr);
        try t.expect(self.session.storage.worker_lane.endpoint_cells.?.ptr == self.bindings.worker[0..].ptr);
        const service = self.runtime.owner.generation.?.service.?;
        try t.expect(self.runtime.control.prerequisite_order == &self.control.collector);
        try t.expect(self.runtime.renderer.prerequisite_order == &self.render.collector);
        try t.expect(self.runtime.control.prerequisite_terminal_order == &self.render.collector);
        const scheduled = self.runtime.control.scheduled.prerequisite_order.?;
        try t.expect(scheduled.control == &self.control.collector and scheduled.render == &self.render.collector and scheduled.worker == &self.worker.collector);
        const events = &self.runtime.owner.group_events;
        try t.expect(events.order_control.?.collector == &self.control.collector);
        try t.expect(events.order_render.?.collector == &self.render.collector);
        try t.expectEqual(events.reset_epoch.load(.acquire), events.order_control.?.generation);
        try t.expectEqual(events.order_control.?.generation, events.order_render.?.generation);
        const attached = service.prerequisite_order.?;
        try t.expect(attached.control == &self.control.collector);
        try t.expect(attached.render == &self.render.collector);
        try t.expect(attached.worker == &self.worker.collector);
        for (service.slots, 0..) |*slot, index| if (slot.occupied) {
            const control_binding = slot.pcm_ring.order_control.?;
            const render_binding = slot.pcm_ring.order_render.?;
            try t.expect(control_binding.collector == attached.control);
            try t.expect(render_binding.collector == attached.render);
            try t.expectEqual(@as(u64, @intCast(index)), control_binding.index);
            try t.expectEqual(control_binding.index, render_binding.index);
            try t.expectEqual(slot.generation, control_binding.generation);
            try t.expectEqual(slot.generation, render_binding.generation);
            self.bound_rings += 1;
        };
    }
    fn expectBindingAdmissionRefused(self: *Host, candidate: *capture.OperationBindingStorage) !void {
        const paused = self.session.worker_driver.pause.load(.acquire);
        const address = candidate.address;
        const used = candidate.used;
        const attached = candidate.attached;
        const frame = self.runtime.renderer.renderFrame();
        const tick = self.runtime.owner.tick;
        const ticket = self.runtime.owner.ingress.next_ticket.load(.acquire);
        const result = self.session.beginBoundOrderPrerequisiteForTest(.{}, 1, self.roles(), candidate);
        try t.expect(result == .not_started);
        try t.expectEqual(error.InvalidState, result.not_started);
        try t.expectEqual(capture.Phase.initialized, self.session.phase);
        try t.expectEqual(paused, self.session.worker_driver.pause.load(.acquire));
        try t.expect(candidate.address == address and candidate.used == used and candidate.attached == attached);
        try t.expectEqual(frame, self.runtime.renderer.renderFrame());
        try t.expectEqual(tick, self.runtime.owner.tick);
        try t.expectEqual(ticket, self.runtime.owner.ingress.next_ticket.load(.acquire));
        try t.expect(self.session.storage.capture == null and self.session.storage.header == null);
        try t.expect(self.session.operation_bindings == null and self.session.prerequisite_order == null);
        try t.expect(self.session.storage.control_lane.endpoint_cells == null and self.session.storage.worker_lane.endpoint_cells == null);
        try t.expect(self.runtime.control.prerequisite_order == null and self.runtime.renderer.prerequisite_order == null);
        try t.expect(self.roles().pristine());
        try t.expectEqual(@as(u64, 0), self.session.control_ordinal);
        try t.expectEqual(@as(u64, 0), self.session.render_driver.ordinal);
        try t.expectEqual(@as(u64, 0), self.session.worker_driver.ordinal);
        try t.expectEqual(@as(u64, 0), self.pcm_callbacks);
        for (0..3) |index| {
            try t.expectEqual(@as(u64, 0), self.audits[index].sequence);
            try t.expectEqual(@as(u64, 0), self.bound_begins[index]);
            try t.expectEqual(@as(u64, 0), self.bound_ends[index]);
        }
    }
    fn expectDetached(self: *Host) !void {
        try t.expectEqual(capture.Phase.detached, self.session.phase);
        try t.expect(self.session.render_driver.joined and self.session.worker_driver.joined);
        try t.expect(self.session.render_driver.thread == null and self.session.worker_driver.thread == null);
        try t.expect(self.session.render_driver.returned.load(.acquire) and self.session.worker_driver.returned.load(.acquire));
        try t.expect(self.runtime.owner.generation.?.retirementAcknowledged());
        try t.expect(self.bindings.address == &self.bindings);
        try t.expect(self.bindings.used and !self.bindings.attached);
        try t.expect(self.session.storage.control_lane.endpoint_cells == null and self.session.storage.worker_lane.endpoint_cells == null);
        // The genuine once-used storage cannot be reinitialized for reuse.
        try t.expectError(error.AlreadyInitialized, self.bindings.initInPlace(self.sink()));
        try t.expect(self.runtime.owner.causal_driver_pin == null and self.runtime.owner.causal_sink == null);
        try t.expect(self.runtime.control.prerequisite_order == null and self.runtime.renderer.prerequisite_order == null);
        try t.expect(self.runtime.control.prerequisite_terminal_order == null and self.runtime.control.scheduled.prerequisite_order == null);
        try t.expect(self.runtime.owner.group_events.order_control == null and self.runtime.owner.group_events.order_render == null);
        for (&self.runtime.control.prepared_groups) |*group| try t.expect(group.terminal.prerequisite_order == null);
        const service = self.runtime.owner.generation.?.service.?;
        try t.expect(service.prerequisite_order == null);
        // Never-opened slots have an undefined Ring. Retained generation
        // identifies slots whose real rings were initialized and then closed.
        for (service.slots) |*slot| if (slot.generation != 0) {
            try t.expect(!slot.occupied);
            try t.expect(slot.pcm_ring.order_control == null and slot.pcm_ring.order_render == null);
        };
        try t.expect(self.session.storage.sealed_terminal == null);
        try t.expect(!self.session.storage.export_claimed.load(.acquire));
        try t.expect((try self.session.storage.pool.tryLease()) == null);
        try t.expectError(error.StaleSession, self.session.status());
    }
    fn cycle(self: *Host) !void {
        for (0..rt.streaming.release_profile.job_capacity + 1) |_| {
            const worked = try self.workerOne();
            try self.consume();
            if (!worked) break;
        } else return error.WorkerDidNotIdle;
        _ = try engine(usize, self.session.controlTick(rt.max_control_drain));
        try self.consume();
        if (self.check_evidence) try self.checkBindings();
        try engine(void, try self.renderOne(frames));
        try self.consume();
        _ = try engine(usize, self.session.controlTick(rt.max_control_drain));
        try self.collect();
    }
    /// Actual cleanup on the original Worker and Render. On a failed assertion
    /// retain every borrowed object unless this same stop/drain/join succeeds.
    fn finish(self: *Host, cancel: bool) !void {
        if (self.session.phase == .detached) return;
        // Exhaustion may leave a genuine operation in flight. Never issue a
        // replacement command or free its borrowers; errdefer retains them.
        if (self.wait_steps_remaining == 0) return error.DriverDidNotReturn;
        if (self.session.phase == .initialized) {
            for (0..32) |_| {
                if (try self.session.shutdownUnstarted()) break;
                _ = try self.workerOne();
            } else return error.UnstartedSourcesDidNotRetire;
            try self.session.joinProducers();
            return self.session.releaseUnstartedOwner();
        }
        if (self.session.phase == .sealed) return self.session.releaseOwner();
        if (cancel) {
            self.check_evidence = false;
            try self.session.cancel();
        }
        if (!self.session.render_driver.started) try self.session.startRender(self, renderMain);
        for (0..256) |_| {
            _ = try engine(usize, self.session.controlTick(rt.max_control_drain));
            try self.collect();
            if ((try self.session.drainStatus()).engine_drained) break;
            if (!self.stop_submitted) switch (self.session.submit(self.runtime.bank_ref.?, .{ .stop = .emergency_ramp })) {
                .not_started => |err| if (err != error.DrainRequired) return err,
                .started => |value| {
                    _ = try value.engine_result;
                    self.stop_submitted = true;
                },
            };
            try self.cycle();
        } else return error.StopDidNotDrain;
        if (!self.session.sources_retiring) try engine(void, self.session.retireDrainedSources());
        try self.consume();
        for (0..32) |_| {
            if ((try self.session.drainStatus()).sources_retired) break;
            _ = try self.workerOne();
            try self.consume();
        } else return error.SourcesDidNotRetire;
        try self.session.joinProducers();
        _ = try engine(usize, self.session.controlTick(rt.max_control_drain));
        try self.collect();
        if (!cancel) {
            _ = try engine(usize, self.session.controlTick(rt.max_control_drain));
            self.final_drain_control_ordinal = self.session.control_ordinal;
            try self.observeOrder();
            try t.expectEqual(self.bound_ends[0] + 1, self.audits[0].seals);
            try t.expect(self.session.storage.control_lane.head.load(.acquire) > self.session.storage.control_lane.tail.load(.acquire));
            try t.expect(self.bindings.attached);
            // Deliberately no serviceAssembler call: the closing method must
            // finish these actual queued facts before it releases sidecars.
        }
        const closing = self.session.finishOrderPrerequisiteForTest();
        if (cancel) {
            try t.expect(closing == .started);
            try t.expectError(error.IncompleteTrace, closing.started.engine_result);
        } else try engine(void, closing);
        try t.expect(!(try self.session.status()).complete);
        try self.session.releaseOwner();
    }
};

fn exerciseBoundSession(reject_first_pcm: bool) !void {
    if (!order.supported_target) return error.SkipZigTest;
    const bytes = try authored.buildWithRejectFallback(true);
    defer a.free(bytes);
    var temporary = t.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.writeFile(t.io, .{ .sub_path = "source.smebank", .data = bytes });
    const file = try temporary.dir.openFile(t.io, "source.smebank", .{});
    defer file.close(t.io);
    var runtime = try example.Runtime.create(a, t.io, bytes, file, 1);
    // Before Session owns a driver, unwind each successful allocation. Once
    // initialized, transfer all custody to the full stop/drain/join guard below.
    var cleanup_owns_resources = false;
    errdefer if (!cleanup_owns_resources) runtime.destroy() catch @panic("unstarted order prerequisite owner did not drain");
    const storage = try a.create(capture.Storage);
    errdefer if (!cleanup_owns_resources) a.destroy(storage);
    storage.* = .{};
    const host = try a.create(Host);
    errdefer if (!cleanup_owns_resources) a.destroy(host);
    host.* = .{ .runtime = &runtime, .session = try capture.Session.init(runtime.owner, storage), .reject_first_pcm = reject_first_pcm };
    var released = false;
    defer if (released) {
        a.destroy(host);
        a.destroy(storage);
    };
    errdefer {
        host.finish(true) catch @panic("order prerequisite cleanup retained live borrowers");
        runtime.destroy() catch @panic("order prerequisite owner did not drain");
        released = true;
    }
    cleanup_owns_resources = true;
    try host.control.initInPlace(.control);
    try host.render.initInPlace(.render);
    try host.worker.initInPlace(.worker);
    try host.bindings.initInPlace(host.sink());
    try host.session.startWorker(host, Host.workerMain);
    const load = try runtime.beginLoad(bytes);
    for (0..32) |_| {
        _ = try host.workerOne();
        if (try runtime.pollLoad(load)) break;
    } else return error.LoadDidNotComplete;
    const original_worker = runtime.owner.worker_thread.?;
    const invalid_begin = host.session.beginBoundOrderPrerequisiteForTest(.{}, 0, host.roles(), &host.bindings);
    try t.expect(invalid_begin == .not_started);
    try t.expectEqual(error.InvalidState, invalid_begin.not_started);
    try t.expect(host.roles().pristine());
    // Admission must reject invalid optional storage before pausing Worker or
    // attaching even one sidecar. No synthetic operations/receipts are used.
    const candidate = try a.create(capture.OperationBindingStorage);
    defer a.destroy(candidate);
    candidate.* = .{};
    try host.expectBindingAdmissionRefused(candidate);
    candidate.* = host.bindings;
    try host.expectBindingAdmissionRefused(candidate); // actual moved copy
    candidate.* = .{};
    try candidate.initInPlace(host.sink());
    candidate.used = true; // explicit inadmissible once-used state
    try host.expectBindingAdmissionRefused(candidate);
    for (0..100_000) |_| {
        try host.chargeWait();
        switch (host.session.beginBoundOrderPrerequisiteForTest(.{}, 1, host.roles(), &host.bindings)) {
            .not_started => |err| {
                try t.expectEqual(error.DrainRequired, err);
                try t.expect(host.roles().pristine());
                std.Thread.yield() catch {};
            },
            .started => |value| {
                try value.engine_result;
                try t.expectEqual(capture.Failure.none, value.recording_failure);
                break;
            },
        }
    } else return error.BeginDidNotPark;
    try host.checkBindings();
    try host.session.startRender(host, Host.renderMain);

    // Public refusals never emit a begin or advance a producer operation.
    const control_ordinal = host.session.control_ordinal;
    const render_ordinal = host.session.render_driver.ordinal;
    const requests = runtime.owner.ingress.next_ticket.load(.acquire);
    const unsupported = host.session.submit(runtime.bank_ref.?, .pause);
    try t.expect(unsupported == .not_started);
    try t.expectEqual(error.UnsupportedOperation, unsupported.not_started);
    const too_large = host.session.controlTick(rt.max_control_drain + 1);
    try t.expect(too_large == .not_started);
    try t.expectEqual(error.UnsupportedCapacity, too_large.not_started);
    const zero_frames = try host.renderOne(0);
    try t.expect(zero_frames == .not_started);
    try t.expectEqual(error.InvalidArgument, zero_frames.not_started);
    try t.expectEqual(control_ordinal, host.session.control_ordinal);
    try t.expectEqual(render_ordinal, host.session.render_driver.ordinal);
    try t.expectEqual(requests, runtime.owner.ingress.next_ticket.load(.acquire));
    try t.expect(host.roles().pristine());
    for (0..3) |index| {
        try t.expectEqual(@as(u64, 0), host.audits[index].sequence);
        try t.expectEqual(@as(u64, 0), host.bound_begins[index]);
        try t.expectEqual(@as(u64, 0), host.bound_ends[index]);
    }
    try t.expectEqual(@as(u64, 0), host.pcm_callbacks);

    _ = try engine(music.MusicRequestTicketV1, host.session.submit(runtime.bank_ref.?, .{ .set_state = .{ .state = authored.source_state } }));
    try host.consume();
    if (reject_first_pcm) {
        const first_frame = runtime.renderer.renderFrame();
        const first_sequence = runtime.renderer.callObservation().sequence;
        try t.expectError(error.InvalidPcm, host.cycle());
        // The expected consumer rejection cannot suppress the real Render
        // that completed before its callback. It is not an engine failure.
        host.check_evidence = false;
        try t.expect(host.rejected_pcm);
        try t.expectEqual(error.InvalidPcm, host.sink_rejection.?);
        try t.expectEqual(@as(u64, 1), host.pcm_callbacks);
        try t.expectEqual(@as(u64, 0), host.bound_pcm);
        try t.expectEqual(first_frame + frames, runtime.renderer.renderFrame());
        try t.expectEqual(first_sequence + 2, runtime.renderer.callObservation().sequence);
        try engine(void, host.render_result);
        try t.expectEqual(capture.Failure.none, host.render_result.started.recording_failure);
        try t.expectEqual(capture.Failure.producer_failure, storage.recordingFailure());
        try t.expect(!(try host.session.status()).complete);
        try t.expect(host.verifier.incomplete());
        try t.expectError(error.InvalidPcm, host.verifier.finish());

        const frame_after_rejection = runtime.renderer.renderFrame();
        const sequence_after_rejection = runtime.renderer.callObservation().sequence;
        const ordinal_after_rejection = host.session.render_driver.ordinal;
        const next_render = try host.renderOne(frames);
        try t.expect(next_render == .started);
        try engine(void, next_render);
        try t.expectEqual(capture.Failure.producer_failure, next_render.started.recording_failure);
        try t.expectEqual(frame_after_rejection + frames, runtime.renderer.renderFrame());
        try t.expectEqual(sequence_after_rejection + 2, runtime.renderer.callObservation().sequence);
        try t.expectEqual(ordinal_after_rejection + 1, host.session.render_driver.ordinal);
        try host.consume();
        try t.expectEqual(capture.Failure.producer_failure, storage.recordingFailure());
        try t.expectEqual(@as(u64, 1), host.pcm_callbacks);

        // The same real stop/retire/join path must finish before freeing any
        // borrowed storage, even though evidence checking is now impossible.
        try host.finish(true);
        try host.expectDetached();
        try t.expectEqual(capture.Failure.producer_failure, storage.recordingFailure());
        try t.expectError(error.InvalidPcm, host.verifier.finish());
        try t.expectEqual(original_worker, runtime.owner.worker_thread.?);
        try t.expectEqual(@as(u64, 0), runtime.provider.wrong_role_calls);
        try t.expect(runtime.provider.file_reads != 0);
        try runtime.destroy();
        released = true;
        return;
    }
    for (0..128) |_| {
        try host.cycle();
        if (host.executed != 0 and host.audits[0].shared_operation and host.audits[1].shared_operation) break;
    } else return error.SharedOperationNotObserved;
    try t.expect(host.bound_rings != 0);
    try t.expect(host.audits[2].service_observed and host.audits[2].seals != 0);
    try t.expectEqual(capture.Failure.none, storage.recordingFailure());
    const frame_before = runtime.renderer.renderFrame();
    const tick_before = runtime.owner.tick;
    const next_before = runtime.owner.ingress.next_ticket.load(.acquire);
    const control_before = host.session.control_ordinal;
    const ordinary_seal = host.session.trySealQuiescent();
    try t.expect(ordinary_seal == .not_started);
    try t.expectEqual(error.UnsupportedOperation, ordinary_seal.not_started);
    const premature_finish = host.session.finishOrderPrerequisiteForTest();
    try t.expect(premature_finish == .not_started);
    try t.expectEqual(error.DrainRequired, premature_finish.not_started);
    try t.expectEqual(frame_before, runtime.renderer.renderFrame());
    try t.expectEqual(tick_before, runtime.owner.tick);
    try t.expectEqual(next_before, runtime.owner.ingress.next_ticket.load(.acquire));
    try t.expectEqual(control_before, host.session.control_ordinal);
    try t.expect(storage.sealed_terminal == null);
    try t.expect(!storage.export_claimed.load(.acquire));
    try t.expect((try storage.pool.tryLease()) == null);

    try host.finish(false);
    try host.verifier.finish();
    try t.expect(!host.verifier.incomplete());
    try t.expect(host.final_drain_control_ordinal != null);
    try t.expectEqual(@as(u8, 2), host.final_drain_bound_endpoints);
    try host.expectDetached();
    for (0..3) |index| {
        try t.expect(host.bound_begins[index] != 0);
        try t.expectEqual(host.audits[index].seals, host.bound_begins[index]);
        try t.expectEqual(host.audits[index].seals, host.bound_ends[index]);
    }
    try t.expectEqual(host.audits[1].seals, host.bound_pcm);
    try t.expectEqual(host.bound_pcm, host.pcm_callbacks);
    try t.expect(host.sink_rejection == null and !host.rejected_pcm);
    try t.expect(host.stop_submitted);
    try t.expectEqual(capture.Phase.detached, host.session.phase);
    try t.expect(host.session.render_driver.joined and host.session.worker_driver.joined);
    try t.expect(host.session.render_driver.thread == null and host.session.worker_driver.thread == null);
    try t.expect(host.session.render_driver.returned.load(.acquire) and host.session.worker_driver.returned.load(.acquire));
    try t.expect(runtime.owner.generation.?.retirementAcknowledged());
    try t.expect(runtime.owner.causal_driver_pin == null and runtime.owner.causal_sink == null);
    try t.expect(runtime.control.prerequisite_order == null and runtime.renderer.prerequisite_order == null);
    const service = runtime.owner.generation.?.service.?;
    try t.expect(service.prerequisite_order == null);
    try t.expect(runtime.control.prerequisite_terminal_order == null and runtime.control.scheduled.prerequisite_order == null);
    try t.expect(runtime.owner.group_events.order_control == null and runtime.owner.group_events.order_render == null);
    for (&runtime.control.prepared_groups) |*group| try t.expect(group.terminal.prerequisite_order == null);
    try t.expect(host.audits[0].scheduler_observed and host.audits[1].scheduler_observed);
    try t.expect(host.audits[1].terminal_observed);
    try t.expect(host.audits[0].queue_observed and host.audits[1].queue_observed);
    // Never-opened slots have an undefined Ring. A nonzero retained slot
    // generation identifies a Ring that was really initialized and closed.
    for (service.slots) |*slot| if (slot.generation != 0) {
        try t.expect(!slot.occupied);
        try t.expect(slot.pcm_ring.order_control == null and slot.pcm_ring.order_render == null);
    };
    try t.expectEqual(original_worker, runtime.owner.worker_thread.?);
    try t.expectEqual(@as(u64, 0), runtime.provider.wrong_role_calls);
    try t.expect(runtime.provider.file_reads != 0);
    try t.expect(storage.sealed_terminal == null);
    try t.expectError(error.StaleSession, host.session.status());
    try t.expect((try storage.pool.tryLease()) == null);
    try t.expectEqual(host.session.control_ordinal, host.audits[0].seals);
    try t.expectEqual(host.session.render_driver.ordinal, host.audits[1].seals);
    try t.expectEqual(host.session.worker_driver.ordinal, host.audits[2].seals);
    try runtime.destroy();
    released = true;
}

test "bound Session matches every actual operation endpoint and PCM before genuine joins and detach" {
    try exerciseBoundSession(false);
}

test "bound Session consumer rejection stays incomplete while real Render continues and genuine cleanup joins" {
    try exerciseBoundSession(true);
}

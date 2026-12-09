//! Deterministic original-owner Worker/Render operation-window overlap.
//! Worker is held only at the existing test-only after_idle stage: its busy
//! release has already happened. This proves overlapping wrapper operations,
//! not concurrent shared-data access, latency, complete coverage, or publication.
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

/// Control is the sole consumer. State survives partial FIFO drains; an empty
/// lane does not end an operation. No producer cells or mutable state are read.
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

    active: ?u64 = null,
    ordinal: u64 = 0,
    runtime_seen: bool = false,
    service_seen: bool = false,
    ring_seen: bool = false,
    worker_idle_after: bool = false,
    consumed_after: bool = false,
    render_service_after: bool = false,
    consumed_index: u64 = 0,
    consumed_generation: u64 = 0,
    last_consumed_after: bool = false,
    last_render_service_after: bool = false,
    last_consumed_index: u64 = 0,
    last_consumed_generation: u64 = 0,

    fn accept(self: *Audit, record: order.Record, role: order.Role, verifier: *Verifier) !void {
        // Observe the original endpoint or valueless point, never a copy
        // reconstructed from an assembled semantic record.
        try verifier.observe(record);
        self.sequence += 1;
        try t.expectEqual(role, record.role);
        try t.expectEqual(self.sequence, record.sequence);
        switch (record.kind) {
            .begin => {
                try t.expect(self.active == null);
                try t.expectEqual(self.operation + 1, record.operation);
                self.active = record.operation;
                self.ordinal = 1;
                self.runtime_seen = false;
                self.service_seen = false;
                self.ring_seen = false;
                self.worker_idle_after = false;
                self.consumed_after = false;
                self.render_service_after = false;
                try t.expect(record.site == null);
            },
            .point => {
                try t.expect(self.active != null);
                try t.expectEqual(self.active.?, record.operation);
                self.ordinal += 1;
                const site = @intFromEnum(record.site.?);
                self.ring_seen = self.ring_seen or site < 0x20;
                self.runtime_seen = self.runtime_seen or (site >= 0x20 and site < 0x40);
                self.service_seen = self.service_seen or (site >= 0x40 and site < 0x80);
                self.scheduler_observed = self.scheduler_observed or (site >= 0x80 and site <= 0x8d);
                self.terminal_observed = self.terminal_observed or site == 0xa0;
                self.queue_observed = self.queue_observed or (site >= 0xb0 and site <= 0xb3);
                self.service_observed = self.service_observed or self.service_seen;
                self.points += 1;
                if (record.edge == .after) {
                    if (record.site == .service_worker_idle) self.worker_idle_after = true;
                    if (record.site == .consumed_release) {
                        try t.expect(record.value != null);
                        self.consumed_after = true;
                        self.consumed_index = record.index;
                        self.consumed_generation = record.generation;
                    }
                    if (record.site == .service_render_consumed and self.consumed_after and
                        record.index == self.consumed_index and record.generation == self.consumed_generation)
                        self.render_service_after = true;
                }
            },
            .end => {
                try t.expect(self.active != null);
                try t.expectEqual(self.active.?, record.operation);
                self.ordinal += 1;
                try t.expectEqual(self.ordinal, record.point_count);
                try t.expectEqual(@as(u32, 0), record.result_code);
                try t.expect(record.site == null);
                self.operation = self.active.?;
                self.seals += 1;
                self.shared_operation = self.shared_operation or (self.runtime_seen and self.service_seen and self.ring_seen);
                self.last_consumed_after = self.consumed_after;
                self.last_render_service_after = self.render_service_after;
                self.last_consumed_index = self.consumed_index;
                self.last_consumed_generation = self.consumed_generation;
                self.active = null;
            },
        }
        try t.expectEqual(self.ordinal, record.point_ordinal);
    }

    fn consume(self: *Audit, lane: *order.RoleCollector, role: order.Role, verifier: *Verifier, remaining: *usize) !void {
        // Snapshot only the published FIFO head, never producer operation state.
        const end = lane.head.load(.acquire);
        var popped: usize = 0;
        while (lane.tail.load(.monotonic) < end) {
            if (popped == 16384 or remaining.* == 0) return error.OrderBudgetExhausted;
            const record = lane.pop() orelse return error.PublishedOrderMissing;
            remaining.* -= 1;
            popped += 1;
            try self.accept(record, role, verifier);
        }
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
    final_drain_control_ordinal: ?u64 = null,
    final_drain_bound_endpoints: u8 = 0,
    worker_command: std.atomic.Value(u8) = .init(0),
    render_command: std.atomic.Value(u8) = .init(0),
    worker_result: capture.Invocation(bool) = .{ .not_started = error.NotCalled },
    render_result: capture.Invocation(void) = .{ .not_started = error.NotCalled },
    render_frames: u32 = frames,
    // Every admitted real Render owns a distinct output slot for this Host's
    // entire lifetime. Only its release-published completion permits a read.
    render_outputs: [1024][frames * 2]f32 = undefined,
    render_completed: [1024]std.atomic.Value(bool) = .{std.atomic.Value(bool).init(false)} ** 1024,
    render_ordinals: [1024]u64 = undefined,
    render_slot: usize = 0,
    render_calls: usize = 0,
    gate_armed: std.atomic.Value(bool) = .init(false),
    gate_entered: std.atomic.Value(bool) = .init(false),
    gate_release: std.atomic.Value(bool) = .init(false),
    gate_timed_out: std.atomic.Value(bool) = .init(false),
    gate_entries: std.atomic.Value(u32) = .init(0),
    // Disjoint lifetime shares of one 3,000,000-yield test allowance.
    // Worker alone mutates its share; Control alone mutates wait_steps_remaining.
    gate_steps_remaining: usize = 1_000_000,
    order_steps_remaining: usize = 4_000_000,
    overlap_worker: ?u64 = null,
    overlap_render: ?u64 = null,
    overlap_pcm: bool = false,
    stop_submitted: bool = false,
    executed: usize = 0,
    bound_rings: usize = 0,
    check_evidence: bool = true,
    // Control lifetime allowance covers load/admission, normal operation, and
    // failure cleanup. No helper or retry replenishes either budget share.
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
                try self.observeThrough(operation.receipt);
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
                // Borrow only callback-local samples. The independently produced
                // output slot was completed and will never be reused.
                try t.expectEqual(@as(usize, pcm.value.frames) * pcm.value.channels, pcm.samples.len);
                const slot: usize = @intCast(pcm.begin_receipt.operation - 1);
                try t.expect(slot < self.render_calls);
                try t.expect(self.render_completed[slot].load(.acquire));
                try t.expectEqual(pcm.begin_receipt.operation, self.render_ordinals[slot]);
                try t.expect(std.mem.eql(u8, std.mem.sliceAsBytes(pcm.samples), std.mem.sliceAsBytes(self.render_outputs[slot][0..pcm.samples.len])));
                if (self.overlap_render) |ordinal| if (pcm.begin_receipt.operation == ordinal) {
                    try t.expect(!self.gate_release.load(.acquire));
                    try t.expect(!self.gate_timed_out.load(.acquire));
                    self.overlap_pcm = true;
                };
                try self.verifier.bind(fact);
                self.bound_pcm += 1;
            },
        }
    }
    fn observeThrough(self: *Host, receipt: order.EndpointReceipt) !void {
        const index = @intFromEnum(receipt.role);
        const lane = switch (receipt.role) {
            .control => &self.control.collector,
            .render => &self.render.collector,
            .worker => &self.worker.collector,
        };
        var popped: usize = 0;
        // Endpoint release precedes semantic release. Missing endpoint is an
        // error, never a wait, speculative observation, or alternate match.
        while (self.audits[index].sequence < receipt.sequence) {
            if (popped == 16384 or self.order_steps_remaining == 0) return error.OrderBudgetExhausted;
            const record = lane.pop() orelse return error.EndpointNotPublished;
            self.order_steps_remaining -= 1;
            popped += 1;
            try self.audits[index].accept(record, receipt.role, &self.verifier);
        }
        try t.expectEqual(order.Failure.none, lane.failureValue());
    }
    fn workerStage(raw: *anyopaque, stage: rt.streaming.stream.WorkerStage, _: u64) void {
        const self: *Host = @ptrCast(@alignCast(raw));
        if (stage != .after_idle or !self.gate_armed.swap(false, .acq_rel)) return;
        _ = self.gate_entries.fetchAdd(1, .monotonic);
        self.gate_entered.store(true, .release);
        while (self.gate_steps_remaining != 0) {
            if (self.gate_release.load(.acquire)) return;
            self.gate_steps_remaining -= 1;
            std.Thread.yield() catch {};
        }
        self.gate_timed_out.store(true, .release);
    }
    fn overlap(self: *Host) !void {
        try t.expectEqual(@as(u8, 0), self.worker_command.load(.acquire));
        try t.expectEqual(@as(u8, 0), self.render_command.load(.acquire));
        const service = self.runtime.owner.generation.?.service.?;
        // Install only between acknowledged Worker commands, then leave the
        // hook and its heap-pinned context unchanged until genuine joins.
        service.test_worker_stage_hook = .{ .context = self, .call = workerStage };
        defer self.gate_release.store(true, .release);
        self.gate_armed.store(true, .release);
        self.worker_command.store(1, .release);
        while (!self.gate_entered.load(.acquire)) {
            try self.chargeWait();
            std.Thread.yield() catch {};
        }
        try t.expect(!self.gate_timed_out.load(.acquire));
        try self.audits[2].consume(&self.worker.collector, .worker, &self.verifier, &self.order_steps_remaining);
        const worker_ordinal = self.audits[2].active orelse return error.WorkerNotOpen;
        try t.expect(self.audits[2].worker_idle_after);
        self.overlap_worker = worker_ordinal;
        self.overlap_render = self.audits[1].operation + 1;
        // There are no Render hooks or waits inside the real render invocation.
        // No Control tick or live slot inspection occurs while Worker is held.
        try engine(void, try self.renderOne(frames));
        try t.expect(!self.gate_timed_out.load(.acquire));
        // Sink itself drains actual FIFO endpoints before binding; only then
        // consume remaining raw points, retaining any still-open Worker state.
        try self.consume();
        try t.expectEqual(self.overlap_render.?, self.audits[1].operation);
        // Render's Ring.peek has no ring_consumed/ring_produced order sites:
        // those current sites belong to Control's availableObservedReplay.
        // Qualify only the actual consumed_release and same-ring Service
        // render_consumed publication emitted by this held-window Render.
        try t.expect(self.audits[1].last_consumed_after);
        try t.expect(self.audits[1].last_render_service_after);
        try t.expect(self.audits[1].last_consumed_generation != 0);
        try t.expect(self.overlap_pcm);
        try t.expectEqual(@as(?u64, worker_ordinal), self.audits[2].active);
        try t.expectEqual(@as(u8, 1), self.worker_command.load(.acquire));
        try t.expect(!self.gate_timed_out.load(.acquire));
        self.gate_release.store(true, .release);
        try self.wait(&self.worker_command);
        self.worker_command.store(0, .release);
        _ = try engine(bool, self.worker_result);
        try t.expectEqual(capture.Failure.none, self.worker_result.started.recording_failure);
        try self.consume();
        try t.expect(self.audits[2].active == null);
        try t.expectEqual(worker_ordinal, self.audits[2].operation);
        try t.expectEqual(@as(u32, 1), self.gate_entries.load(.acquire));
        try t.expect(!self.gate_timed_out.load(.acquire));
        try self.checkBindings();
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
                const slot = self.render_slot;
                self.render_result = driver.render(self.render_outputs[slot][0 .. @as(usize, self.render_frames) * 2], self.render_frames);
                self.render_ordinals[slot] = self.session.render_driver.ordinal;
                self.render_completed[slot].store(true, .release);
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
        if (self.render_calls == self.render_outputs.len) return error.RenderBudgetExhausted;
        self.render_slot = self.render_calls;
        self.render_calls += 1;
        self.render_frames = count;
        self.render_command.store(1, .release);
        try self.wait(&self.render_command);
        defer self.render_command.store(0, .release);
        return self.render_result;
    }
    fn observeOrder(self: *Host) !void {
        if (self.check_evidence) {
            try self.audits[0].consume(&self.control.collector, .control, &self.verifier, &self.order_steps_remaining);
            try self.audits[1].consume(&self.render.collector, .render, &self.verifier, &self.order_steps_remaining);
            try self.audits[2].consume(&self.worker.collector, .worker, &self.verifier, &self.order_steps_remaining);
        } else {
            // A failed evidence assertion must not suppress genuine cleanup.
            while (self.control.collector.pop() != null) {}
            while (self.render.collector.pop() != null) {}
            while (self.worker.collector.pop() != null) {}
        }
    }
    fn consume(self: *Host) !void {
        // Admission is one command per role (at most two during overlap),
        // with Control operations consumed synchronously. Thus the optional
        // raw snapshot drain cannot create an unbounded endpoint backlog.
        _ = try self.session.serviceAssembler(4096);
        try self.observeOrder();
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
        // Release before ANY cleanup assertion/operation. A pending genuine
        // call must return before dispatching another call or touching slots.
        self.gate_release.store(true, .release);
        if (self.session.phase == .detached) return;
        if (self.worker_command.load(.acquire) == 1) try self.wait(&self.worker_command);
        if (self.render_command.load(.acquire) == 1) try self.wait(&self.render_command);
        self.worker_command.store(0, .release);
        self.render_command.store(0, .release);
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
        self.runtime.owner.generation.?.service.?.test_worker_stage_hook = null;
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

fn exerciseBoundSession() !void {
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
    host.* = .{ .runtime = &runtime, .session = try capture.Session.init(runtime.owner, storage) };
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

    _ = try engine(music.MusicRequestTicketV1, host.session.submit(runtime.bank_ref.?, .{ .set_state = .{ .state = authored.source_state } }));
    try host.consume();
    for (0..128) |_| {
        try host.cycle();
        if (host.executed != 0 and host.audits[0].shared_operation and host.audits[1].shared_operation) break;
    } else return error.SharedOperationNotObserved;
    try t.expect(host.bound_rings != 0);
    try t.expect(host.audits[2].service_observed and host.audits[2].seals != 0);
    try t.expectEqual(capture.Failure.none, storage.recordingFailure());
    try host.overlap();
    try t.expectEqual(capture.Failure.none, storage.recordingFailure());
    try t.expect(storage.sealed_terminal == null);
    try t.expect(!storage.export_claimed.load(.acquire));
    try t.expect((try storage.pool.tryLease()) == null);

    try host.finish(false);
    for (host.audits) |audit| try t.expect(audit.active == null);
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
    try t.expect(host.overlap_worker != null and host.overlap_render != null and host.overlap_pcm);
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

test "bound Session binds genuine endpoints and PCM while original Worker operation encloses real Render" {
    try exerciseBoundSession();
}

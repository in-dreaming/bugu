//! Finite host for the new public opaque profile; no raw runtime access.
pub const support = @import("support.zig");
const h = support;
const std = h.std;
const t = h.t;
const a = h.a;
const music = h.music;
const f = h.f;
pub const Identity = music.MusicRuntime.ResidentBindingIdentityV1;
pub const Ticket = music.MusicRuntime.ResidentRebindTicketV1;
pub const Binding = music.MusicRuntime.ResidentCommittedBindingV1;
pub const Budget = @import("sme-owned-stream-stage-budget").Budget;
pub const Host = struct {
    started: @TypeOf(std.Io.Clock.awake.now(t.io)),
    budget: *Budget,
    allocator: std.mem.Allocator,
    plain: []u8,
    stream: []u8,
    admission: h.rt.virtual_voice.Admission,
    session: *h.Session,
    worker: h.Worker,
    provider: h.Provider,
    actual: *music.BankSourceProviderV2,
    bank: ?music.MusicBankRefV1 = null,
    ticket: ?Ticket = null,
    output: [h.quantum * 2]f32 = undefined,
    ticks: usize = 0,
    quanta: usize = 0,
    entry_frame: u64 = 0,
    completions: [128]h.rt.Completion = undefined,
    completion_count: usize = 0,
    request_accepted: usize = 0,
    request_terminal: usize = 0,
    shutdown_started: bool = false,
    closed: bool = false,

    pub fn create() !*Host {
        const started = std.Io.Clock.awake.now(t.io);
        var retain = false;
        const self = try a.create(Host);
        errdefer if (!retain) a.destroy(self);
        const budget = try a.create(Budget);
        errdefer if (!retain) a.destroy(budget);
        budget.* = Budget.init(a, @sizeOf(Host) + @sizeOf(Budget));
        const allocator = budget.allocator();
        const plain = try f.buildPlain(allocator);
        errdefer if (!retain) allocator.free(plain);
        const stream = try f.buildStream(allocator);
        errdefer if (!retain) allocator.free(stream);
        const admission = try f.admissionFromBank(allocator, plain);
        const actual = try music.BankSourceProviderV2.create(allocator, stream, .{});
        errdefer if (!retain) actual.destroy() catch @panic("unused actual provider cleanup failed");
        const provider_bytes = try actual.retainedBytes();
        var input: [127]f32 = undefined;
        for (&input, 0..) |*value, i| value.* = f.sfxPcm(i);
        const session = try h.Session.create(allocator, h.configuration, admission, .{ .event_id = h.event_id, .mono_48k_samples = &input });
        self.* = .{ .started = started, .budget = budget, .allocator = allocator, .plain = plain, .stream = stream, .admission = admission, .session = session,
            .worker = .{ .session = session }, .provider = undefined, .actual = actual };
        self.provider = .{ .actual = actual, .worker = &self.worker, .session = session };
        // Thread creation failure does not justify freeing a still-live facade.
        self.worker.start() catch |err| {
            retain = true;
            std.debug.print("owned stream startup retained facade after spawn failure: {s}\n", .{@errorName(err)});
            // No Worker exists; returning retains the aggregate/backing on purpose.
            // Caller must not continue to qualifying cases after this first failure.
            return error.WorkerStartupRetained;
        };
        std.debug.print("owned-stream fixture plain={d}, stream={d}, provider-retained={d}, observation-buffer={d} bytes\n", .{plain.len, stream.len, provider_bytes, @sizeOf(@TypeOf(self.provider.events))});
        return self;
    }
    pub fn tick(self: *Host) !void {
        if (self.started.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds >= 120 * std.time.ns_per_s) return error.FixedCaseWallBudgetExceeded;
        if (self.ticks >= h.max_control_ticks) return error.FixedControlBudgetExceeded;
        self.ticks += 1;
        _ = try self.session.controlTick(h.rt.max_control_drain);
    }
    pub fn step(self: *Host) !void {
        _ = try self.worker.one();
        try self.tick();
        if (self.quanta >= h.max_render_quanta) return error.FixedFrameBudgetExceeded;
        if ((try self.session.lossStatus()).lost) try self.session.drainShutdown() else try self.session.renderInto(&self.output, h.quantum);
        self.quanta += 1;
        try self.tick();
    }
    pub fn load(self: *Host) !void {
        const ticket = try self.session.loadPlain(self.plain);
        _ = try self.worker.one();
        const loaded = try self.session.pollLoad(ticket);
        try t.expect(loaded == .ready);
        self.bank = loaded.ready.bank;
        try self.session.acknowledgeLoad(ticket);
        try t.expectError(error.InvalidHandle, self.session.pollLoad(ticket));
    }
    pub fn waitRequest(self: *Host, ticket: music.MusicRequestTicketV1) !music.PhaseReceipt {
        var accepted: usize = 0;
        for (0..32) |_| {
            while (try self.session.pollReceipt()) |receipt| {
                try t.expectEqualDeep(ticket, receipt.ticket);
                switch (receipt.event) {
                    .accepted => { accepted += 1; self.request_accepted += 1; },
                    .terminal => |terminal| {
                        self.request_terminal += 1;
                        try t.expectEqual(@as(usize, 1), accepted);
                        try t.expect(terminal == .executed);
                        try t.expectEqual(.executed, terminal.executed.outcome);
                        return terminal.executed;
                    },
                }
            }
            try self.step();
        }
        return error.RequestNotExecutedWithinBudget;
    }
    pub fn start(self: *Host) !void {
        self.entry_frame = (try self.waitRequest(try self.session.start(self.bank.?, f.state))).effective_frame;
        for (0..3) |_| try self.step();
    }
    pub fn stop(self: *Host) !void {
        _ = try self.waitRequest(try self.session.stop(self.bank.?));
        for (0..32) |_| {
            const drain = try self.session.shutdownStatus();
            if (drain.active_music_groups == 0 and drain.retired_music_groups == 0 and drain.pending_plans == 0) return;
            try self.step();
        }
        return error.StopNotDrainedWithinBudget;
    }
    pub fn beginUnload(self: *Host) !Identity {
        const previous = try self.session.bindingIdentity();
        self.session.unload(self.bank.?) catch |err| if (err != error.DrainPending) return err;
        return previous;
    }
    pub fn finishUnload(self: *Host, previous: Identity) !void {
        for (0..48) |_| {
            const snapshot = try self.session.snapshot();
            if (snapshot.state == .uninitialized and snapshot.bank == null) {
                self.bank = null;
                try t.expectEqualDeep(previous, try self.session.bindingIdentity());
                const d = try self.session.shutdownStatus();
                try t.expect(!d.unloading and d.sample_leases == 0 and d.provider_sources == 0 and !d.source_close_pending);
                return;
            }
            try self.step();
        }
        return error.UnloadNotDrainedWithinBudget;
    }
    pub fn unload(self: *Host) !Identity {
        const previous = try self.beginUnload();
        try self.finishUnload(previous);
        return previous;
    }
    pub fn initialDrained(self: *Host) !Identity {
        try self.load();
        return self.unload();
    }
    pub fn prepare(self: *Host, previous: Identity, stream: bool) !Ticket {
        const ticket = if (stream) try self.session.prepareStream(previous, self.stream, self.provider.api()) else try self.session.preparePlain(previous, self.plain);
        self.ticket = ticket;
        return ticket;
    }
    pub fn waitStage(self: *Host) !music.MusicRuntime.ResidentRebindResultV1 {
        for (0..48) |_| {
            const result = try self.session.pollStage(self.ticket.?);
            if (result != .preparing) return result;
            _ = try self.worker.one();
            try self.tick();
        }
        return error.StageNotSettledWithinBudget;
    }
    pub fn ackStage(self: *Host) !void {
        const ticket = self.ticket.?;
        try self.session.acknowledgeStage(ticket);
        self.ticket = null;
        try t.expectError(error.InvalidHandle, self.session.pollStage(ticket));
    }
    pub fn commit(self: *Host, previous: Identity, stream: bool) !Binding {
        const ticket = try self.prepare(previous, stream);
        try t.expect((try self.waitStage()) == .prepared);
        const before = try self.session.status();
        const binding = try self.session.commitStopped(ticket);
        self.bank = binding.bank;
        const after = try self.session.status();
        try t.expectEqual(before.frame, after.frame);
        try t.expectEqual(before.render_calls, after.render_calls);
        try t.expect(binding.binding_serial > previous.binding_serial);
        try t.expect(binding.bank.asset_generation > previous.bank.asset_generation);
        try t.expectEqual(previous.bank.context, binding.bank.context);
        try t.expectError(error.InvalidState, self.session.start(binding.bank, f.state));
        try t.expectError(error.DrainPending, self.session.makeReady(binding));
        try self.ackStage();
        try self.session.makeReady(binding);
        return binding;
    }
    pub fn drainCompletions(self: *Host) !void {
        while (try self.session.pollCompletion()) |completion| {
            if (self.completion_count == self.completions.len) return error.FixedCompletionObservationExceeded;
            self.completions[self.completion_count] = completion;
            self.completion_count += 1;
        }
    }
    pub fn completionCount(self: *const Host, instance: h.rt.InstanceHandle) usize {
        var count: usize = 0;
        for (self.completions[0..self.completion_count]) |completion| if (completion.instance.eql(instance)) { count += 1; };
        return count;
    }
    pub fn pcm(self: *Host, oracle: *const f.Oracle, sfx_start: ?u64) !void {
        const begin = (try self.session.status()).frame;
        try self.step();
        var audible = false;
        for (0..h.quantum) |i| {
            const frame = begin + i;
            if (frame < self.entry_frame) return error.PcmBeforeEntry;
            const wanted = try oracle.stereoAt(frame - self.entry_frame);
            const right = self.output[i * 2 + 1];
            const left = self.output[i * 2];
            try t.expect(std.math.isFinite(left) and std.math.isFinite(right));
            audible = audible or right != 0;
            try t.expectApproxEqAbs(wanted, right, h.pcm_tolerance);
            var effect: f32 = 0;
            if (sfx_start) |start_frame| {
                if (frame < start_frame) return error.PcmBeforeSfx;
                const offset = frame - start_frame;
                const ramp = @min(@as(f64, 1), @as(f64, @floatFromInt(offset)) / 128.0);
                effect = @floatCast(@as(f64, f.sfxPcm(@intCast(offset % 127))) * 0.25 * ramp);
            }
            try t.expectApproxEqAbs(effect, left - right, h.pcm_tolerance);
        }
        try t.expect(audible);
    }
    pub fn beginShutdown(self: *Host) !void {
        self.shutdown_started = true;
        self.session.beginShutdown() catch |err| switch (err) {
            error.DrainPending, error.CommandQueueFull => {},
            else => return err,
        };
    }
    pub fn finish(self: *Host) !void {
        self.provider.released.store(true, .release);
        if (self.worker.request.load(.acquire) != self.worker.completed.load(.acquire)) _ = try self.worker.finishOne(self.worker.request.load(.acquire));
        if (!self.shutdown_started) try self.beginShutdown();
        const initial_loss = try self.session.lossStatus();
        if (initial_loss.pending and !initial_loss.lost) try self.session.serviceDeviceLoss(.resume_phase);
        for (0..64) |_| {
            if (self.ticket) |_| {
                const result = try self.session.pollStage(self.ticket.?);
                if (result != .preparing and result != .prepared) try self.ackStage();
            }
            while (try self.session.pollReceipt()) |_| {}
            try self.drainCompletions();
            const loss = try self.session.lossStatus();
            if (loss.lost) self.session.reopen(loss.epoch) catch |err| switch (err) {
                error.DrainPending => {},
                else => return err,
            };
            const d = try self.session.shutdownStatus();
            if (!(try self.session.lossStatus()).pending and d.control_drained and d.load_transactions == 0 and d.active_music_groups == 0 and d.retired_music_groups == 0 and d.sample_leases == 0 and d.provider_sources == 0 and !d.source_close_pending and self.ticket == null and (try self.session.status()).binding.?.current == null and !(try self.session.status()).sfx_credit_held) break;
            try self.step();
        }
        // A real join is required before final destruction. No future caller
        // remains on any facade lane, including the callback notification lane.
        try self.worker.join();
        const report = try self.session.close();
        self.closed = true;
        if (report.shutdown.sample_leases != 0 or report.shutdown.live_instances != 0) @panic("closed facade reported retained runtime custody");
        self.provider.expectReturned() catch @panic("closed facade did not return real provider custody");
        self.actual.destroy() catch @panic("closed facade provider still bound");
        self.allocator.free(self.plain);
        self.allocator.free(self.stream);
        std.debug.print("owned-stream requested bytes peak={d}; host-external={d}; OS/codec/RSS excluded\n", .{self.budget.peak.load(.acquire), @sizeOf(Host) + @sizeOf(Budget)});
        if (self.budget.used.load(.acquire) != @sizeOf(Host) + @sizeOf(Budget)) @panic("owned stream budget leaked requested bytes");
        a.destroy(self.budget);
        a.destroy(self);
    }
    pub fn cleanup(self: *Host) void {
        if (self.closed) {
            self.actual.destroy() catch return;
            self.allocator.free(self.plain);
            self.allocator.free(self.stream);
            a.destroy(self.budget);
            a.destroy(self);
            return;
        }
        self.finish() catch |err| {
            self.provider.released.store(true, .release);
            if (self.worker.thread != null) self.worker.join() catch {};
            std.debug.print("owned stream cleanup retained live backing; no free claimed: {s}\n", .{@errorName(err)});
        };
    }
};

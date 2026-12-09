//! Actual opaque Host; all heap state is charged to fixture's static512MiB counter.
pub const f = @import("fixture.zig");
const std = @import("std");
const a = f.a;
const t = f.t;
const h = f.h;
const music = f.music;
const V2 = music.MusicSourceProviderV2;
const Token = music.SourceBindingTokenV2;
pub const Provider = struct {
    inner: h.Provider,
    target_last: ?u64 = null,
    fail_target_once: bool = false,
    failures: usize = 0,
    opened: usize = 0,
    source_tokens: [12]u64 = @splat(0),
    source_ids: [12]u64 = @splat(0),
    reads_by_source: [12]usize = @splat(0),
    pub fn api(self: *Provider) V2 {
        return .{ .context = self, .bind = bind, .open = open, .read_at = read, .close = close, .unbind = unbind };
    }
    fn bind(raw: *anyopaque, id: music.SourceIdentityV2) V2.Error!Token {
        const self: *Provider = @ptrCast(@alignCast(raw));
        return h.Provider.bind(&self.inner, id);
    }
    fn open(raw: *anyopaque, binding: Token, request: V2.Request) V2.Error!V2.Opened {
        const self: *Provider = @ptrCast(@alignCast(raw));
        const opened = try h.Provider.open(&self.inner, binding, request);
        std.debug.assert(self.opened < self.source_tokens.len);
        self.source_tokens[self.opened] = opened.token;
        self.source_ids[self.opened] = request.sound_id;
        self.opened += 1;
        if (request.sound_id == f.last_target_sound) self.target_last = opened.token;
        return opened;
    }
    fn read(raw: *anyopaque, binding: Token, source: u64, offset: u64, bytes: []u8) V2.Error!void {
        const self: *Provider = @ptrCast(@alignCast(raw));
        for (self.source_tokens[0..self.opened], 0..) |token, index| {
            if (token == source) self.reads_by_source[index] += 1;
        }
        if (self.fail_target_once and self.target_last == source) {
            self.fail_target_once = false;
            self.failures += 1;
            self.inner.event(.read, binding, source, error.SourceReadFailed);
            return error.SourceReadFailed;
        }
        try h.Provider.read(&self.inner, binding, source, offset, bytes);
    }
    fn close(raw: *anyopaque, binding: Token, source: u64) V2.Error!void {
        const self: *Provider = @ptrCast(@alignCast(raw));
        return h.Provider.close(&self.inner, binding, source);
    }
    fn unbind(raw: *anyopaque, binding: Token) V2.Error!void {
        const self: *Provider = @ptrCast(@alignCast(raw));
        return h.Provider.unbind(&self.inner, binding);
    }
};
pub const Host = struct {
    bytes: []u8,
    pcm: []f32,
    frames: usize = 0,
    ticks: usize = 0,
    quanta: usize = 0,
    peak_instances: u32 = 0,
    peak_windows: u32 = 0,
    session: *f.Session,
    worker: h.Worker,
    provider: Provider,
    actual: *music.BankSourceProviderV2,
    load_ticket: ?music.MusicLoadTicketV1 = null,
    bank: ?music.MusicBankRefV1 = null,
    receipts: [32]f.Receipt = undefined,
    receipt_count: usize = 0,
    pub fn create(opt_in: bool) !*Host {
        return createVariant(opt_in, .valid);
    }
    pub fn createVariant(opt_in: bool, variant: f.Variant) !*Host {
        var retain = false;
        const self = try a.create(Host);
        errdefer if (!retain) a.destroy(self);
        const bytes = try f.buildVariant(variant);
        errdefer if (!retain) a.free(bytes);
        const pcm = try a.alloc(f32, f.max_frames * 2);
        errdefer if (!retain) a.free(pcm);
        const admission = try f.base.admissionFromBank(a, bytes);
        const actual = try music.BankSourceProviderV2.create(a, bytes, .{});
        errdefer if (!retain) actual.destroy() catch @panic("unused bank provider retained custody");
        const silence = [_]f32{0};
        const sfx: f.Session.SfxInput = .{ .event_id = h.event_id, .mono_48k_samples = &silence };
        const session = if (opt_in) try f.Session.createSelectorStreamCrossfadeV1(a, f.config, admission, sfx, f.transition_ids) else try f.Session.create(a, f.config, admission, sfx);
        retain = true;
        self.* = .{ .bytes = bytes, .pcm = pcm, .session = session, .worker = .{ .session = session }, .actual = actual, .provider = undefined };
        self.provider = .{ .inner = .{ .actual = actual, .worker = &self.worker, .session = session } };
        self.worker.start() catch |original| {
            self.finish() catch |cleanup_error| std.debug.print("crossfade spawn failed {s}; cleanup retained {s}\n", .{ @errorName(original), @errorName(cleanup_error) });
            return original;
        };
        return self;
    }
    pub fn load(self: *Host) !void {
        const ticket = try self.session.loadDirectStreamCrossfade(self.bytes, self.provider.api());
        self.load_ticket = ticket;
        for (0..64) |_| {
            _ = try self.worker.one();
            const result = try self.session.pollLoad(ticket);
            switch (result) {
                .pending => {},
                .ready => |ready| {
                    self.bank = ready.bank;
                    try self.session.acknowledgeLoad(ticket);
                    self.load_ticket = null;
                    return;
                },
                .failed => return error.ActualDirectStreamLoadFailed,
            }
        }
        return error.FixedLoadBudgetExceeded;
    }
    pub fn collect(self: *Host) !void {
        while (try self.session.pollReceipt()) |receipt| {
            if (self.receipt_count == self.receipts.len) return error.FixedReceiptBudgetExceeded;
            self.receipts[self.receipt_count] = receipt;
            self.receipt_count += 1;
        }
        while (try self.session.pollCompletion()) |_| {}
    }
    pub fn tick(self: *Host) !void {
        if (self.ticks >= 2048) return error.FixedControlBudgetExceeded;
        self.ticks += 1;
        _ = try self.session.controlTick(h.rt.max_control_drain);
        try self.collect();
    }
    pub fn step(self: *Host) !void {
        // Each active stem can queue its own short high-water top-up. Allow
        // four active jobs plus four target jobs on the same real Worker,
        // without raising the total-call budget; stop early when it is idle.
        if (self.worker.thread != null) for (0..8) |_| {
            if (!try self.worker.one()) break;
        };
        try self.tick();
        if (self.quanta >= 512 or self.frames + 256 > f.max_frames) return error.FixedFrameBudgetExceeded;
        try self.session.renderInto(self.pcm[self.frames * 2 ..][0..512], 256);
        self.frames += 256;
        self.quanta += 1;
        try self.tick();
        const observed = try self.session.shutdownStatus();
        self.peak_instances = @max(self.peak_instances, observed.live_instances);
        self.peak_windows = @max(self.peak_windows, observed.prepared_stream_windows);
    }
    pub fn pair(self: *Host, ticket: f.Ticket) !?f.Terminal {
        var accepted: usize = 0;
        var terminal: ?f.Terminal = null;
        for (self.receipts[0..self.receipt_count]) |receipt| if (std.meta.eql(receipt.ticket, ticket)) {
            switch (receipt.event) {
                .accepted => accepted += 1,
                .terminal => |result| {
                    try t.expect(terminal == null);
                    terminal = result;
                },
            }
        };
        if (terminal != null) try t.expectEqual(@as(usize, 1), accepted);
        return terminal;
    }
    pub fn wait(self: *Host, ticket: f.Ticket) !f.Terminal {
        for (0..480) |_| {
            if (try self.pair(ticket)) |terminal| return terminal;
            try self.step();
        }
        try self.diagnose();
        return error.FixedTerminalBudgetExceeded;
    }
    pub fn diagnose(self: *Host) !void {
        // Bounded public observations only, after each actual Worker handshake.
        std.debug.print("crossfade diagnostic frames={d} ticks={d} worker_calls={d} receipts={d} provider_failures={d} source_ids={any} reads_by_source={any} counts={any} snapshot={any} status={any} shutdown={any}\n", .{ self.frames, self.ticks, self.worker.calls, self.receipt_count, self.provider.failures, self.provider.source_ids, self.provider.reads_by_source, self.actual.counts, try self.session.snapshot(), try self.session.status(), try self.session.shutdownStatus() });
    }
    pub fn start(self: *Host) !music.PhaseReceipt {
        const result = try self.wait(try self.session.start(self.bank.?, f.state_source));
        try t.expect(result == .executed);
        return result.executed;
    }
    pub fn boolean(self: *Host, enabled: bool) !void {
        const before = try self.session.snapshot();
        const ticket = try self.session.setStreamCrossfadeContextBool(self.bank.?, f.context_key, enabled);
        const terminal = try self.wait(ticket);
        try t.expect(terminal == .control_applied);
        const after = try self.session.snapshot();
        try t.expectEqual(before.committed_segment, after.committed_segment);
        try t.expectEqual(before.transport_epoch, after.transport_epoch);
    }
    pub fn renderTo(self: *Host, minimum: u64) !void {
        while (self.frames < minimum) try self.step();
    }
    pub fn pending(self: *Host) !void {
        for (0..32) |_| {
            if ((try self.session.snapshot()).pending) return;
            try self.step();
        }
        return error.NoActualPendingTransition;
    }
    pub fn stopped(self: *Host) !void {
        for (0..64) |_| {
            const d = try self.session.shutdownStatus();
            if (d.active_music_groups + d.retired_music_groups + d.pending_plans + d.prepared_stream_windows + d.in_flight_requests + d.queued_requests + d.live_instances == 0) return;
            try self.step();
        }
        return error.FixedStopDrainBudgetExceeded;
    }
    pub fn finish(self: *Host) !void {
        // A failed operation can leave an outstanding handshake. Acquire it
        // before cleanup observes plain Worker-owned provider fields.
        if (self.worker.thread != null and self.worker.request.load(.acquire) != self.worker.completed.load(.acquire)) _ = try self.worker.finishOne(self.worker.request.load(.acquire));
        self.provider.fail_target_once = false;
        self.session.beginShutdown() catch |err| switch (err) {
            error.DrainPending, error.CommandQueueFull => {},
            else => return err,
        };
        for (0..96) |_| {
            if (self.load_ticket) |ticket| {
                const actual = try self.session.pollLoad(ticket);
                if (actual != .pending) {
                    try self.session.acknowledgeLoad(ticket);
                    self.load_ticket = null;
                }
            }
            try self.collect();
            const d = try self.session.shutdownStatus();
            const status = try self.session.status();
            if (self.load_ticket == null and status.binding != null and status.binding.?.current == null and d.control_drained and d.load_transactions == 0 and d.active_music_groups == 0 and d.retired_music_groups == 0 and d.sample_leases == 0 and d.provider_sources == 0 and !d.source_close_pending) break;
            try self.step();
        } else return error.FixedShutdownDrainBudgetExceeded;
        try self.worker.join();
        const closed = try self.session.close();
        if (closed.shutdown.sample_leases != 0 or closed.shutdown.live_instances != 0) @panic("closed crossfade facade retained resources");
        self.provider.inner.expectReturned() catch @panic("provider tokens not actually returned");
        self.actual.destroy() catch @panic("closed crossfade provider remained bound");
        a.free(self.pcm);
        a.free(self.bytes);
        a.destroy(self);
    }
    pub fn cleanup(self: *Host) void {
        self.finish() catch |err| {
            self.worker.join() catch {};
            std.debug.print("crossfade unresolved Worker/facade backing retained: {s}\n", .{@errorName(err)});
        };
    }
};

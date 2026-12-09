//! A1 new-root WIP. Only the source-authored synthetic fixture and public API.
//! No old mixed provider root/Rig, internal owner pointer, device or socket.
//! Fixed 10-case plan; declarations/cases are being completed, not executed.
pub const std = @import("std");
pub const audio = @import("bugu_audio");
pub const f = @import("sme-owned-stream-stage-fixture");
pub const music = audio.music;
pub const rt = audio.runtime;
pub const t = std.testing;
pub const a = t.allocator;
pub const Session = music.OwnedStreamStageSessionV1;
pub const V2 = music.MusicSourceProviderV2;
pub const Token = music.SourceBindingTokenV2;
pub const quantum: u32 = 256;
pub const max_worker_calls: usize = 4096;
pub const max_control_ticks: usize = 2048;
pub const max_render_quanta: usize = 256;
pub const event_id: u64 = 17;
pub const pcm_tolerance: f32 = 0.00002;
pub const configuration: music.MusicRuntimeConfigV1 = .{ .kind = .offline, .control_driver = .integrated, .quantum_frames = quantum, .streaming_reservation = .release_profile };

pub const Deadline = struct {
    start: @TypeOf(std.Io.Clock.awake.now(t.io)),
    pub fn begin() Deadline { return .{ .start = std.Io.Clock.awake.now(t.io) }; }
    pub fn expired(self: Deadline) bool { return self.start.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds >= 5 * std.time.ns_per_s; }
};

/// All real Worker operations use this one persistent normal-stack thread,
/// including initial load. Host reads plain result/provider facts only after
/// the corresponding completion acquire. No detached thread or hidden pool.
pub const Worker = struct {
    session: *Session,
    request: std.atomic.Value(usize) = .init(0),
    completed: std.atomic.Value(usize) = .init(0),
    quit: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),
    thread_id: std.atomic.Value(u64) = .init(0),
    failure: ?anyerror = null,
    worked: bool = false,
    calls: usize = 0,
    // Default keeps every existing root's4096 cap. Only the separately
    // proposed persistent scene root selects its finite whole-scene budget.
    call_budget: enum { single_transition, scene_cycle } = .single_transition,
    thread: ?std.Thread = null,
    pub fn start(self: *Worker) !void { self.thread = try std.Thread.spawn(.{}, run, .{self}); }
    pub fn run(self: *Worker) void {
        self.thread_id.store(@intCast(std.Thread.getCurrentId()), .release);
        defer self.finished.store(true, .release);
        var done: usize = 0;
        while (true) {
            const requested = self.request.load(.acquire);
            if (requested != done) {
                self.failure = null;
                self.worked = self.session.workerOne() catch |err| blk: { self.failure = err; break :blk false; };
                done = requested;
                self.completed.store(done, .release);
                continue;
            }
            if (self.quit.load(.acquire)) return;
            std.Thread.yield() catch {};
        }
    }
    pub fn beginOne(self: *Worker) !usize {
        if (self.calls >= (if (self.call_budget == .scene_cycle) @as(usize, 32768) else max_worker_calls)) return error.FixedWorkerBudgetExceeded;
        if (self.completed.load(.acquire) != self.request.load(.acquire)) return error.WorkerCallAlreadyActive;
        self.calls += 1;
        self.request.store(self.calls, .release);
        return self.calls;
    }
    pub fn finishOne(self: *Worker, serial: usize) !bool {
        const deadline = Deadline.begin();
        while (self.completed.load(.acquire) != serial) {
            if (deadline.expired()) return error.WorkerHandshakeTimedOut;
            std.Thread.yield() catch {};
        }
        if (self.failure) |err| return err;
        return self.worked;
    }
    pub fn one(self: *Worker) !bool { return self.finishOne(try self.beginOne()); }
    pub fn join(self: *Worker) !void {
        if (self.thread == null) return;
        self.quit.store(true, .release);
        const deadline = Deadline.begin();
        while (!self.finished.load(.acquire)) {
            if (deadline.expired()) return error.WorkerJoinNotConfirmed;
            std.Thread.yield() catch {};
        }
        self.thread.?.join();
        self.thread = null;
    }
};

pub const Operation = enum { bind, open, read, close, unbind };
pub const ProviderEvent = struct {
    operation: Operation,
    thread: u64,
    binding: Token,
    source: u64 = 0,
    failure: ?V2.Error = null,
};
pub const Fault = struct { operation: Operation, attempt: usize };
/// External provider wrapper delegates to genuine bank-backed bytes. It can
/// fail one declared callback before delegation, never manufacture successful
/// tokens, decoded PCM, readiness or a retirement result. Observations belong
/// to Worker and are read by Host only after its actual request completion.
pub const Provider = struct {
    actual: *music.BankSourceProviderV2,
    worker: *Worker,
    session: *Session,
    fault: ?Fault = null,
    attempts: [5]usize = @splat(0),
    events: [32768]ProviderEvent = undefined,
    count: usize = 0,
    overflow: bool = false,
    wrong_thread: bool = false,
    pause_open: bool = false,
    entered: std.atomic.Value(bool) = .init(false),
    released: std.atomic.Value(bool) = .init(false),
    reenter: bool = false,
    reentry_status_error: ?anyerror = null,
    reentry_tick_error: ?anyerror = null,
    reentry_close_error: ?anyerror = null,
    loss_notify: ?Session.NotifyResult = null,
    loss_error: ?anyerror = null,
    pub fn api(self: *Provider) V2 { return .{ .context = self, .bind = bind, .open = open, .read_at = read, .close = close, .unbind = unbind }; }
    pub fn event(self: *Provider, operation: Operation, binding: Token, source: u64, failure: ?V2.Error) void {
        const thread: u64 = @intCast(std.Thread.getCurrentId());
        self.wrong_thread = self.wrong_thread or thread != self.worker.thread_id.load(.acquire);
        if (self.count == self.events.len) { self.overflow = true; return; }
        self.events[self.count] = .{ .operation = operation, .thread = thread, .binding = binding, .source = source, .failure = failure };
        self.count += 1;
    }
    pub fn fail(self: *Provider, operation: Operation) bool {
        const index = @intFromEnum(operation);
        self.attempts[index] += 1;
        return if (self.fault) |fault| fault.operation == operation and fault.attempt == self.attempts[index] else false;
    }
    pub fn bind(raw: *anyopaque, identity: music.SourceIdentityV2) V2.Error!Token {
        const self: *Provider = @ptrCast(@alignCast(raw));
        const attempted: Token = .{ .context = identity.context, .runtime_generation = identity.runtime_generation, .incarnation = 0 };
        if (self.fail(.bind)) { self.event(.bind, attempted, 0, error.SourceUnavailable); return error.SourceUnavailable; }
        const delegate = self.actual.provider();
        const token = delegate.bind(delegate.context, identity) catch |err| { self.event(.bind, attempted, 0, err); return err; };
        self.event(.bind, token, 0, null);
        return token;
    }
    pub fn open(raw: *anyopaque, binding: Token, request: V2.Request) V2.Error!V2.Opened {
        const self: *Provider = @ptrCast(@alignCast(raw));
        if (self.pause_open and !self.entered.swap(true, .acq_rel)) {
            while (!self.released.load(.acquire)) std.Thread.yield() catch {};
        }
        if (self.reenter) {
            self.reenter = false;
            if (self.session.status()) |_| {} else |err| self.reentry_status_error = err;
            if (self.session.controlTick(rt.max_control_drain)) |_| {} else |err| self.reentry_tick_error = err;
            if (self.session.close()) |_| {} else |err| self.reentry_close_error = err;
            if (self.session.signalLost()) |value| self.loss_notify = value else |err| self.loss_error = err;
        }
        if (self.fail(.open)) { self.event(.open, binding, 0, error.SourceUnavailable); return error.SourceUnavailable; }
        const delegate = self.actual.provider();
        const result = delegate.open(delegate.context, binding, request) catch |err| { self.event(.open, binding, 0, err); return err; };
        self.event(.open, binding, result.token, null);
        return result;
    }
    pub fn read(raw: *anyopaque, binding: Token, source: u64, offset: u64, destination: []u8) V2.Error!void {
        const self: *Provider = @ptrCast(@alignCast(raw));
        if (self.fail(.read)) { self.event(.read, binding, source, error.SourceReadFailed); return error.SourceReadFailed; }
        const delegate = self.actual.provider();
        delegate.read_at(delegate.context, binding, source, offset, destination) catch |err| { self.event(.read, binding, source, err); return err; };
        self.event(.read, binding, source, null);
    }
    pub fn close(raw: *anyopaque, binding: Token, source: u64) V2.Error!void {
        const self: *Provider = @ptrCast(@alignCast(raw));
        if (self.fail(.close)) { self.event(.close, binding, source, error.SourceCloseFailed); return error.SourceCloseFailed; }
        const delegate = self.actual.provider();
        delegate.close(delegate.context, binding, source) catch |err| { self.event(.close, binding, source, err); return err; };
        self.event(.close, binding, source, null);
    }
    pub fn unbind(raw: *anyopaque, binding: Token) V2.Error!void {
        const self: *Provider = @ptrCast(@alignCast(raw));
        if (self.fail(.unbind)) { self.event(.unbind, binding, 0, error.SourceCloseFailed); return error.SourceCloseFailed; }
        const delegate = self.actual.provider();
        delegate.unbind(delegate.context, binding) catch |err| { self.event(.unbind, binding, 0, err); return err; };
        self.event(.unbind, binding, 0, null);
    }
    pub fn awaitOpen(self: *Provider) !void {
        const deadline = Deadline.begin();
        while (!self.entered.load(.acquire)) {
            if (deadline.expired()) return error.ProviderPauseNotReached;
            std.Thread.yield() catch {};
        }
    }
    pub fn expectReturned(self: *const Provider) !void {
        try t.expect(!self.overflow and !self.wrong_thread);
        try t.expect(self.actual.binding == null);
        try t.expectEqual(@as(usize, 0), self.actual.counts.live);
        try t.expectEqual(self.actual.counts.opened, self.actual.counts.closed);
        try t.expectEqual(self.actual.counts.binds, self.actual.counts.unbound);
        // A successful open is paired with one successful close of the exact
        // original binding+source token, not merely a coincident zero counter.
        for (self.events[0..self.count], 0..) |opened, i| {
            if (opened.operation != .open or opened.failure != null) continue;
            var closed: usize = 0;
            for (self.events[i + 1 .. self.count]) |closed_event| if (closed_event.operation == .close and closed_event.failure == null and closed_event.source == opened.source and std.meta.eql(closed_event.binding, opened.binding)) { closed += 1; };
            try t.expectEqual(@as(usize, 1), closed);
        }
    }
};

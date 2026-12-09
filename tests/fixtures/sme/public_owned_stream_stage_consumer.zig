//! Candidate external package consumer. Source-only: not compiled or executed.
//! One public opaque facade, synthetic memory, normal Worker stack, finite work.
//! No fixture/private imports, raw owner, network, device or fault injection.
const std = @import("std");
const audio = @import("bugu_audio");
const music = audio.music;
const rt = audio.runtime;
const Session = music.OwnedStreamStageSessionV1;
const Identity = music.MusicRuntime.ResidentBindingIdentityV1;
const Ticket = music.MusicRuntime.ResidentRebindTicketV1;
const Binding = music.MusicRuntime.ResidentCommittedBindingV1;
const quantum: u32 = 256;
const max_worker_calls: usize = 4096;
const max_control_ticks: usize = 2048;
const max_render_quanta: usize = 256;
const event_id: u64 = 17;
const pcm_tolerance: f32 = 0.00002;
const state = music.MusicStateId.fromName("owned-stream-state") catch unreachable;
const configuration: music.MusicRuntimeConfigV1 = .{ .kind = .offline, .control_driver = .integrated, .quantum_frames = quantum, .streaming_reservation = .release_profile };
var io: std.Io = undefined;
var a: std.mem.Allocator = undefined;
const Contract = struct {
    schema: u32,
    plain_bank_sha256: [32]u8, stream_bank_sha256: [32]u8,
    plain_content_hash: [32]u8, stream_content_hash: [32]u8,
    platform: @FieldType(rt.virtual_voice.Admission, "platform"),
    profile: rt.virtual_voice.VoiceCapacityProfile,
    oracle_start_frame: u64, oracle_frames: u32,
    plain_stems: [4][]const f32, stream_stems: [4][]const f32,
    source_frames: u32, sample_rate: u32, stem_count: usize, quantum: u32, state_id: u64, segment_id: u64,
    sound_ids: [4]u64, event_id: u64, sfx_frames: u32, pcm_tolerance: f32,
};
const Provenance = struct {
    schema: u32, source_commit_claim: []const u8, source_tree_claim: []const u8,
    fixture_sha256: []const u8, generator_sha256: []const u8, contract_sha256: [32]u8,
    plain_bank_sha256: [32]u8, stream_bank_sha256: [32]u8,
    plain_content_hash: [32]u8, stream_content_hash: [32]u8,
};
const Oracle = struct {
    stems: [4][]const f32,
    fn stereoAt(self: *const Oracle, cursor: u64) !f32 {
        if (cursor >= 8192) return error.FixedOracleWindowExceeded;
        var sum: f64 = 0;
        for (self.stems) |samples| sum += @as(f64, samples[@intCast(cursor)]) * @sqrt(@as(f64, 0.5));
        return @floatCast(sum);
    }
};
fn sfxPcm(frame: usize) f32 { return if (frame % 127 < 63) 0.125 else -0.125; }
fn returned(provider: *const music.BankSourceProviderV2) !void {
    try t.expect(provider.binding == null and provider.counts.live == 0);
    try t.expect(provider.counts.opened == provider.counts.closed);
    try t.expect(provider.counts.binds == provider.counts.unbound);
}
const t = struct {
    fn expect(ok: bool) !void {
        if (!ok) return error.ConsumerContractFailed;
    }
    fn expectEqual(expected: anytype, actual: anytype) !void {
        try expect(expected == actual);
    }
    fn expectEqualDeep(expected: anytype, actual: @TypeOf(expected)) !void {
        try expect(std.meta.eql(expected, actual));
    }
    fn expectError(expected: anyerror, result: anytype) !void {
        if (result) |_| return error.ExpectedPublicRejection else |actual| try expect(actual == expected);
    }
    fn expectApproxEqAbs(expected: f32, actual: f32, tolerance: f32) !void {
        try expect(std.math.isFinite(expected) and std.math.isFinite(actual) and @abs(expected - actual) <= tolerance);
    }
};
fn hexIdentity(value: []const u8, length: usize) !void {
    try t.expect(value.len == length);
    for (value) |c| try t.expect((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'));
}
fn decode(comptime filename: []const u8, expected: [32]u8) ![]u8 {
    const hex = @embedFile(filename);
    if (hex.len % 2 != 0) return error.InvalidHexLength;
    const bytes = try a.alloc(u8, hex.len / 2);
    errdefer a.free(bytes);
    _ = try std.fmt.hexToBytes(bytes, hex);
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    try t.expectEqualDeep(expected, hash);
    return bytes;
}
const Budget = struct {
    backing: std.mem.Allocator,
    used: std.atomic.Value(usize),
    peak: std.atomic.Value(usize),
    pub const limit: usize = 512 * 1024 * 1024;
    pub fn init(backing: std.mem.Allocator, external_bytes: usize) Budget {
        return .{ .backing = backing, .used = .init(external_bytes), .peak = .init(external_bytes) };
    }
    pub fn allocator(self: *Budget) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn reserve(self: *Budget, bytes: usize) bool {
        var old = self.used.load(.acquire);
        while (true) {
            if (bytes > limit or old > limit - bytes) return false;
            if (self.used.cmpxchgWeak(old, old + bytes, .acq_rel, .acquire)) |actual| old = actual else {
                _ = self.peak.fetchMax(old + bytes, .monotonic);
                return true;
            }
        }
    }
    fn release(self: *Budget, bytes: usize) void {
        const old = self.used.fetchSub(bytes, .acq_rel);
        if (old < bytes) @panic("test requested-byte budget underflow");
    }
    fn alloc(raw: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(raw));
        if (!self.reserve(len)) return null;
        return self.backing.rawAlloc(len, alignment, ra) orelse blk: { self.release(len); break :blk null; };
    }
    fn resize(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) bool {
        const self: *Budget = @ptrCast(@alignCast(raw));
        const growth = len -| memory.len;
        if (!self.reserve(growth)) return false;
        if (!self.backing.rawResize(memory, alignment, len, ra)) { self.release(growth); return false; }
        self.release(memory.len -| len);
        return true;
    }
    fn remap(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(raw));
        const growth = len -| memory.len;
        if (!self.reserve(growth)) return null;
        const result = self.backing.rawRemap(memory, alignment, len, ra) orelse { self.release(growth); return null; };
        self.release(memory.len -| len);
        return result;
    }
    fn free(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Budget = @ptrCast(@alignCast(raw));
        self.backing.rawFree(memory, alignment, ra);
        self.release(memory.len);
    }
};

pub const Deadline = struct {
    start: @TypeOf(std.Io.Clock.awake.now(io)),
    pub fn begin() Deadline { return .{ .start = std.Io.Clock.awake.now(io) }; }
    pub fn expired(self: Deadline) bool { return self.start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds >= 5 * std.time.ns_per_s; }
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
        if (self.calls >= max_worker_calls) return error.FixedWorkerBudgetExceeded;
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


pub const Host = struct {
    started: @TypeOf(std.Io.Clock.awake.now(io)),
    plain: []u8,
    stream: []u8,
    session: *Session,
    worker: Worker,
    actual: *music.BankSourceProviderV2,
    bank: ?music.MusicBankRefV1 = null,
    ticket: ?Ticket = null,
    output: [quantum * 2]f32 = undefined,
    ticks: usize = 0,
    quanta: usize = 0,
    entry_frame: u64 = 0,
    completions: [128]rt.Completion = undefined,
    completion_count: usize = 0,
    request_accepted: usize = 0,
    request_terminal: usize = 0,
    shutdown_started: bool = false,
    closed: bool = false,

    pub fn create(plain: []u8, stream: []u8, admission: rt.virtual_voice.Admission) !*Host {
        var retain = false;
        const self = try a.create(Host);
        errdefer if (!retain) a.destroy(self);
        const actual = try music.BankSourceProviderV2.create(a, stream, .{});
        errdefer if (!retain) actual.destroy() catch unreachable;
        try t.expect(actual.stream_count == 4);
        var input: [127]f32 = undefined;
        for (&input, 0..) |*sample, i| sample.* = sfxPcm(i);
        const session = try Session.create(a, configuration, admission, .{ .event_id = event_id, .mono_48k_samples = &input });
        // After create succeeds the backing remains live until a true close.
        retain = true;
        self.* = .{ .started = std.Io.Clock.awake.now(io), .plain = plain, .stream = stream,
            .session = session, .worker = .{ .session = session }, .actual = actual };
        try self.worker.start();
        return self;
    }
    pub fn tick(self: *Host) !void {
        if (self.started.durationTo(std.Io.Clock.awake.now(io)).nanoseconds >= 120 * std.time.ns_per_s) return error.FixedCaseWallBudgetExceeded;
        if (self.ticks >= max_control_ticks) return error.FixedControlBudgetExceeded;
        self.ticks += 1;
        _ = try self.session.controlTick(rt.max_control_drain);
    }
    pub fn step(self: *Host) !void {
        _ = try self.worker.one();
        try self.tick();
        if (self.quanta >= max_render_quanta) return error.FixedFrameBudgetExceeded;
        if ((try self.session.lossStatus()).lost) try self.session.drainShutdown() else try self.session.renderInto(&self.output, quantum);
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
        self.entry_frame = (try self.waitRequest(try self.session.start(self.bank.?, state))).effective_frame;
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
        const ticket = if (stream) try self.session.prepareStream(previous, self.stream, self.actual.provider()) else try self.session.preparePlain(previous, self.plain);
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
        try t.expectError(error.InvalidState, self.session.start(binding.bank, state));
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
    pub fn completionCount(self: *const Host, instance: rt.InstanceHandle) usize {
        var count: usize = 0;
        for (self.completions[0..self.completion_count]) |completion| if (completion.instance.eql(instance)) { count += 1; };
        return count;
    }
    pub fn pcm(self: *Host, oracle: *const Oracle, sfx_start: ?u64) !void {
        const begin = (try self.session.status()).frame;
        try self.step();
        var audible = false;
        for (0..quantum) |i| {
            const frame = begin + i;
            if (frame < self.entry_frame) return error.PcmBeforeEntry;
            const wanted = try oracle.stereoAt(frame - self.entry_frame);
            const right = self.output[i * 2 + 1];
            const left = self.output[i * 2];
            try t.expect(std.math.isFinite(left) and std.math.isFinite(right));
            audible = audible or right != 0;
            try t.expectApproxEqAbs(wanted, right, pcm_tolerance);
            var effect: f32 = 0;
            if (sfx_start) |start_frame| {
                if (frame < start_frame) return error.PcmBeforeSfx;
                const offset = frame - start_frame;
                const ramp = @min(@as(f64, 1), @as(f64, @floatFromInt(offset)) / 128.0);
                effect = @floatCast(@as(f64, sfxPcm(@intCast(offset % 127))) * 0.25 * ramp);
            }
            try t.expectApproxEqAbs(effect, left - right, pcm_tolerance);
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
        try returned(self.actual);
        self.actual.destroy() catch @panic("closed facade provider still bound");
        a.free(self.plain);
        a.free(self.stream);
        a.destroy(self);
    }
    // Failure never frees live facade/provider/source backing. Confirm Worker
    // join where possible, then let the failed process retain its allocations.
    pub fn retainFailure(self: *Host) void {
        self.worker.join() catch |err| {
            std.debug.print("owned stream consumer retained Worker/backing: {s}\n", .{@errorName(err)});
        };
    }
};

pub fn main(init: std.process.Init) !void {
    io = init.io;
    // Requested allocator bytes only; excludes native codec malloc and stacks.
    var budget = Budget.init(std.heap.page_allocator, 0);
    a = budget.allocator();
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, a);
    _ = args.next();
    if (args.next() != null) return error.UnexpectedArgument;
    args.deinit();
    const parsed = try std.json.parseFromSlice(Contract, a, @embedFile("public-runtime/owned-stream-stage-contract.json"), .{ .ignore_unknown_fields = false });
    const contract = parsed.value;
    const provenance_parsed = try std.json.parseFromSlice(Provenance, a, @embedFile("public-runtime/OWNED-STREAM-STAGE-PROVENANCE.json"), .{ .ignore_unknown_fields = false });
    const provenance = provenance_parsed.value;
    // Claims are cross-checked, not treated as authenticated git provenance.
    try t.expect(contract.schema == 1 and provenance.schema == 1);
    var contract_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(@embedFile("public-runtime/owned-stream-stage-contract.json"), &contract_hash, .{});
    try t.expectEqualDeep(provenance.contract_sha256, contract_hash);
    try hexIdentity(provenance.source_commit_claim, 40);
    try hexIdentity(provenance.source_tree_claim, 40);
    try hexIdentity(provenance.fixture_sha256, 64);
    try hexIdentity(provenance.generator_sha256, 64);
    try t.expectEqualDeep(contract.plain_bank_sha256, provenance.plain_bank_sha256);
    try t.expectEqualDeep(contract.stream_bank_sha256, provenance.stream_bank_sha256);
    try t.expectEqualDeep(contract.plain_content_hash, provenance.plain_content_hash);
    try t.expectEqualDeep(contract.stream_content_hash, provenance.stream_content_hash);
    try t.expect(!std.meta.eql(contract.plain_bank_sha256, contract.stream_bank_sha256));
    try t.expect(!std.meta.eql(contract.plain_content_hash, contract.stream_content_hash));
    try t.expect(contract.oracle_start_frame == 0 and contract.oracle_frames == 8192);
    try t.expect(contract.source_frames == 384000 and contract.quantum == quantum);
    try t.expect(contract.sample_rate == 48000 and contract.stem_count == 4);
    try t.expect(contract.event_id == event_id and contract.sfx_frames == 127 and contract.pcm_tolerance == pcm_tolerance);
    try t.expectEqual(try music.hashName("owned-stream-state"), contract.state_id);
    try t.expectEqual(try music.hashName("owned-stream-segment"), contract.segment_id);
    inline for (.{ "owned-stream-0", "owned-stream-1", "owned-stream-2", "owned-stream-3" }, 0..) |name, i| try t.expectEqual(try music.hashName(name), contract.sound_ids[i]);
    for (contract.plain_stems) |samples| {
        try t.expect(samples.len == 8192);
        for (samples) |sample| try t.expect(std.math.isFinite(sample));
    }
    for (contract.stream_stems) |samples| {
        try t.expect(samples.len == 8192);
        for (samples) |sample| try t.expect(std.math.isFinite(sample));
    }
    const plain = try decode("public-runtime/owned-stream-stage-plain-bank.hex", contract.plain_bank_sha256);
    const stream = try decode("public-runtime/owned-stream-stage-stream-bank.hex", contract.stream_bank_sha256);
    const admission = try rt.virtual_voice.admitWithPlatform(contract.platform, contract.profile);
    const plain_oracle: Oracle = .{ .stems = contract.plain_stems };
    const stream_oracle: Oracle = .{ .stems = contract.stream_stems };
    const host = try Host.create(plain, stream, admission);
    var host_live = true;
    // No catch path frees banks, provider, facade or allocator bookkeeping.
    // On timeout custody remains in this failed process; no success is printed.
    errdefer if (host_live) host.retainFailure();
    const same_session = host.session;
    try host.load();
    try t.expectEqualDeep(contract.plain_content_hash, (try host.session.snapshot()).bank_content_hash);
    try host.start();
    try host.pcm(&plain_oracle, null);
    const first = try host.session.bindingIdentity();
    try host.stop();
    const previous = try host.unload();
    try t.expectEqualDeep(first, previous);
    try host.drainCompletions();
    try t.expect(host.actual.counts.bind_attempts == 0 and host.actual.counts.open_attempts == 0);
    const streamed = try host.commit(previous, true);
    try t.expectEqualDeep(contract.stream_content_hash, (try host.session.snapshot()).bank_content_hash);
    try t.expectError(error.StaleAssetGeneration, host.session.start(first.bank, state));
    const stream_identity = try host.session.bindingIdentity();
    try t.expect(stream_identity.transport_epoch > previous.transport_epoch);
    try host.start();
    try host.pcm(&stream_oracle, null);
    try t.expect(host.actual.counts.binds == 1 and host.actual.counts.opened == 4 and host.actual.counts.read_attempts > 0);
    const sfx_start = (try host.session.status()).frame;
    const sfx = try host.session.postEvent(event_id);
    try t.expectError(error.ResourceLimitExceeded, host.session.postEvent(event_id));
    try t.expect((try host.session.status()).sfx_credit_held);
    try host.pcm(&stream_oracle, sfx_start);
    try host.drainCompletions();
    try t.expect(host.completionCount(sfx) == 0);
    try t.expect((try host.session.status()).sfx_credit_held);
    try host.session.stopEvent(sfx);
    for (0..8) |_| {
        try host.step();
        try host.drainCompletions();
        if (!(try host.session.status()).sfx_credit_held) break;
    }
    try t.expect(host.completionCount(sfx) == 1);
    try t.expect(!(try host.session.status()).sfx_credit_held);
    try t.expectError(error.InvalidHandle, host.session.stopEvent(sfx));
    try host.pcm(&stream_oracle, null);
    try host.stop();
    const stream_old = try host.unload();
    try t.expectEqualDeep(stream_identity, stream_old);
    try returned(host.actual);
    try t.expect(host.actual.counts.opened == 4 and host.actual.counts.binds == 1);
    const final = try host.commit(stream_old, false);
    try t.expect(final.binding_serial > streamed.binding_serial);
    try t.expectEqualDeep(contract.plain_content_hash, (try host.session.snapshot()).bank_content_hash);
    try host.start();
    try host.pcm(&plain_oracle, null);
    try t.expect(host.session == same_session);
    try t.expect((try host.session.status()).host_completion_loss.dropped_records == 0);
    try t.expect(host.request_accepted > 0 and host.request_accepted == host.request_terminal);
    try host.finish();
    host_live = false;
    parsed.deinit();
    provenance_parsed.deinit();
    try t.expect(budget.used.load(.acquire) == 0);
    try std.Io.File.stdout().writeStreamingAll(io, "sme-public-owned-stream-stage-consumer: PASS\n");
}

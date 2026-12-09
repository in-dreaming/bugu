//! Bounded example project application host. Source candidate: not executed.
//! Public opaque owner only; real normal-stack Worker and bank-memory provider.
//! File I/O is finite host startup/output, never a runtime file provider.
const std = @import("std");
const audio = @import("bugu_audio");
const music = audio.music;
const rt = audio.runtime;
const Session = music.OwnedStreamStageSessionV1;
const Identity = music.MusicRuntime.ResidentBindingIdentityV1;
const Ticket = music.MusicRuntime.ResidentRebindTicketV1;
const Binding = music.MusicRuntime.ResidentCommittedBindingV1;
const quantum: u32 = 256;
const max_frames: u32 = 393216;
const max_render_quanta: usize = max_frames / quantum;
const max_worker_calls: usize = 4096;
const max_control_ticks: usize = 8192;
const max_bank_bytes: usize = 16 * 1024 * 1024;
const max_script_bytes: usize = 16 * 1024;
const max_report_bytes: usize = 1024 * 1024;
const max_output_bytes: usize = 4 * 1024 * 1024;
const event_id: u64 = 17;
const state = music.MusicStateId.fromName("explore") catch unreachable;
const configuration: music.MusicRuntimeConfigV1 = .{ .kind = .offline, .control_driver = .integrated, .quantum_frames = quantum, .streaming_reservation = .release_profile };
var io: std.Io = undefined;
var a: std.mem.Allocator = undefined;
const Script = struct {
    schema: []const u8,
    sample_rate: u32,
    quantum_frames: u32,
    music_frames_per_stage: u32,
    sfx_start_source_frame: u32,
    sfx_stop_source_frame: u32,
    actions: []const []const u8,
    scene: ?[]const u8 = null,
    fn validate(self: Script, scene_switch: bool) !void {
        if (scene_switch) {
            try t.expect(std.mem.eql(u8, self.schema, "bugu.sme.owned-stream-stage-script/v2"));
            try t.expect(std.mem.eql(u8, self.scene orelse return error.SceneScriptRequired, "explore-combat-stopped"));
            try t.expect(self.sample_rate == 48000 and self.quantum_frames == quantum and self.music_frames_per_stage == 72000);
            try t.expect(self.sfx_start_source_frame == 24576 and self.sfx_stop_source_frame == 57344 and self.actions.len == 5);
            for ([_][]const u8{ "plain_initial", "explore_stream", "combat_stream_with_sfx", "plain_return", "shutdown" }, self.actions) |want, got| try t.expect(std.mem.eql(u8, want, got));
            return;
        }
        try t.expect(self.scene == null);
        try t.expect(std.mem.eql(u8, self.schema, "bugu.sme.owned-stream-stage-script/v1"));
        try t.expect(self.sample_rate == 48000 and self.quantum_frames == quantum);
        try t.expect(self.music_frames_per_stage == 96000 and self.sfx_start_source_frame == 24576 and self.sfx_stop_source_frame == 57344);
        try t.expect(self.actions.len == 4);
        for ([_][]const u8{ "plain_initial", "stream_with_sfx", "plain_return", "shutdown" }, self.actions) |want, got| try t.expect(std.mem.eql(u8, want, got));
    }
};
const Metrics = struct { sample_count: usize = 0, finite: bool = true, peak: f64 = 0, rms: f64 = 0, clipped_samples: usize = 0, nonzero_samples: usize = 0 };
const StageFact = struct {
    kind: enum { plain_initial, stream, explore_stream, combat_stream, plain_return },
    entry_frame: u64, compare_start_frame: u64, compare_end_frame: u64 = 0,
    source_start_frame: u64 = 0, requested_music_frames: u32 = 96000,
    binding_serial: u64, transport_epoch: u64, asset_generation: u64,
    bank_content_sha256: [64]u8,
    metrics: Metrics = .{},
};
const RequestFact = struct {
    request_id: u64, submitted_frame: u64, bank_context: u64, asset_generation: u64,
    accepted_count: usize = 0, accepted_control_tick: ?u64 = null, accepted_render_frame: ?u64 = null,
    terminal: ?[]const u8 = null, terminal_observed_frame: ?u64 = null, effective_frame: ?u64 = null,
};
const Artifact = struct { name: []const u8, bytes: usize, sha256: [64]u8 };
const ProviderHandoff = struct {
    explore_closed: usize, explore_unbound: usize, explore_live: usize, explore_binding_idle: bool,
    combat_binds_before: usize, combat_opened_before: usize, at_frame: u64, old_bank_rejected: bool = false,
};
const Report = struct {
    scene: ?[]const u8 = null,
    combat_bank_sha256: ?[64]u8 = null, combat_content_sha256: ?[64]u8 = null,
    provider_handoff: ?ProviderHandoff = null,
    combat_provider_binds: usize = 0, combat_provider_unbound: usize = 0, combat_provider_opened: usize = 0,
    combat_provider_closed: usize = 0, combat_provider_read_attempts: usize = 0, combat_provider_live: usize = 0,
    combat_provider_destroyed: bool = false,
    schema: []const u8 = "bugu.sme.owned-stream-stage-report/v1",
    scope: []const u8 = "bounded_lantern_owned_stage_offline",
    result: []const u8 = "failed",
    error_name: ?[]const u8 = null, cleanup_error: ?[]const u8 = null,
    sample_rate: u32 = 48000, channels: u32 = 2, rendered_frames: u64 = 0,
    plain_bank_sha256: [64]u8 = @splat('0'), stream_bank_sha256: [64]u8 = @splat('0'),
    plain_content_sha256: [64]u8 = @splat('0'), stream_content_sha256: [64]u8 = @splat('0'),
    sfx_wav_sha256: [64]u8 = @splat('0'), script_sha256: [64]u8 = @splat('0'), output_sha256: ?[64]u8 = null,
    platform_id: u64 = 0, platform_profile_sha256: [64]u8 = @splat('0'), resident_limit_bytes: u64 = 0,
    voice_real_capacity: u32 = 8, voice_resident_budget_bytes: u64 = 64 * 1024 * 1024, voice_stream_budget_bytes: u64 = 192 * 1024 * 1024,
    original_score_sha256: []const u8 = "ba5985ccb7009b8666d0f563aea91b32b2b7ab286e4b9da6ead71c7ebe6550bb",
    original_generator_sha256: []const u8 = "a59277f25b17bf830495995eae432b960a4e020ff6b4f91831294f977a9229a5",
    source_material: []const u8 = "example project explore four independent stems; stinger-resolve used only as independent looping SFX",
    stages: []const StageFact = &.{}, requests: []const RequestFact = &.{},
    request_accepted: usize = 0, request_terminal: usize = 0, stage_acknowledgements: usize = 0,
    sfx_start_frame: ?u64 = null, sfx_stop_frame: ?u64 = null, sfx_completion_count: usize = 0,
    sfx_instance: ?rt.InstanceHandle = null,
    sfx_stop_excluded_frames: u32 = 256, sfx_looping: bool = true,
    provider_binds: usize = 0, provider_unbound: usize = 0, provider_opened: usize = 0,
    provider_closed: usize = 0, provider_read_attempts: usize = 0, provider_live: usize = 0,
    worker_joined: bool = false, session_closed: bool = false, provider_destroyed: bool = false,
    shutdown_sample_leases: u64 = 0, shutdown_live_instances: u64 = 0,
    host_completion_dropped: u64 = 0, same_session: bool = false,
    complete_recording: bool = false, fresh_owner_replay_verified: bool = false, diagnostics_complete: bool = false,
    diagnostics_scope: []const u8 = "bounded lifecycle facts only; no trace/recording/replay artifact",
    oracle_scope: []const u8 = "independent oracle required; stable stage windows only, left SFX stop-ramp 256 frames excluded",
    metrics: Metrics = .{}, worker_calls: usize = 0, control_ticks: usize = 0,
    render_quanta: usize = 0, requested_allocator_peak_before_artifact_bytes: usize = 0,
    requested_allocator_limit_bytes: usize = 512 * 1024 * 1024,
    allocator_observation: []const u8 = "requested-byte peak observed after shutdown, before artifact serialization; not final RSS",
    allocator_limit_excludes: []const u8 = "native codec malloc, thread stacks, OS and RSS",
    max_render_frames: u32 = max_frames, max_worker_calls: usize = 4096, max_control_ticks: usize = 8192,
    output_budget_bytes: usize = max_output_bytes, wall_budget_seconds: u32 = 120,
    artifacts: []const Artifact = &.{},
};
const t = struct {
    fn expect(ok: bool) !void { if (!ok) return error.DemoContractFailed; }
    fn expectEqual(expected: anytype, actual: anytype) !void { try expect(expected == actual); }
    fn expectEqualDeep(expected: anytype, actual: @TypeOf(expected)) !void { try expect(std.meta.eql(expected, actual)); }
    fn expectError(expected: anyerror, result: anytype) !void { if (result) |_| return error.ExpectedPublicRejection else |actual| try expect(actual == expected); }
};
fn returned(provider: *const music.BankSourceProviderV2) !void {
    try t.expect(provider.binding == null and provider.counts.live == 0);
    try t.expect(provider.counts.opened == provider.counts.closed and provider.counts.binds == provider.counts.unbound);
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
        if (old < bytes) @panic("demo requested-byte budget underflow");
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
    pub fn start(self: *Worker) !void { self.thread = try std.Thread.spawn(.{}, Worker.run, .{self}); }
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
    report: *Report,
    pcm: []f32,
    stages: [4]StageFact = undefined,
    stage_count: usize = 0,
    request_facts: [16]RequestFact = undefined,
    request_fact_count: usize = 0,
    sfx: ?rt.InstanceHandle = null,
    started: @TypeOf(std.Io.Clock.awake.now(io)),
    plain: []u8,
    stream: []u8,
    combat: ?[]u8 = null,
    combat_actual: ?*music.BankSourceProviderV2 = null,
    active_combat: bool = false,
    music_frames: u32 = 96000,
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

    pub fn create(plain: []u8, stream: []u8, combat: ?[]u8, admission: rt.virtual_voice.Admission, sfx_samples: []const f32, report: *Report, pcm: []f32) !*Host {
        var retain = false;
        const self = try a.create(Host);
        errdefer if (!retain) a.destroy(self);
        const actual = try music.BankSourceProviderV2.create(a, stream, .{});
        errdefer if (!retain) actual.destroy() catch unreachable;
        try t.expect(actual.stream_count == 4);
        const combat_actual = if (combat) |bytes| try music.BankSourceProviderV2.create(a, bytes, .{}) else null;
        errdefer {
            if (!retain) { if (combat_actual) |provider| provider.destroy() catch unreachable; }
        }
        if (combat_actual) |provider| try t.expect(provider.stream_count == 4);
        const session = try Session.create(a, configuration, admission, .{ .event_id = event_id, .mono_48k_samples = sfx_samples });
        // After create succeeds the backing remains live until a true close.
        retain = true;
        self.* = .{ .report = report, .pcm = pcm, .started = std.Io.Clock.awake.now(io), .plain = plain, .stream = stream,
            .session = session, .worker = .{ .session = session }, .actual = actual,
            .combat = combat, .combat_actual = combat_actual, .music_frames = if (combat != null) 72000 else 96000 };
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
        try t.expect(!(try self.session.lossStatus()).lost);
        const before = (try self.session.status()).frame;
        try t.expect(before == self.report.rendered_frames);
        try self.session.renderInto(&self.output, quantum);
        const offset: usize = @intCast(self.report.rendered_frames * 2);
        @memcpy(self.pcm[offset..][0..quantum * 2], &self.output);
        self.report.rendered_frames += quantum;
        self.quanta += 1;
        try t.expect((try self.session.status()).frame == self.report.rendered_frames);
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
    pub fn waitRequest(self: *Host, ticket: music.MusicRequestTicketV1, submitted_frame: u64) !music.PhaseReceipt {
        if (self.request_fact_count == self.request_facts.len) return error.RequestFactBudgetExceeded;
        const index = self.request_fact_count;
        self.request_facts[index] = .{ .request_id = ticket.request_id, .submitted_frame = submitted_frame, .bank_context = ticket.bank.context, .asset_generation = ticket.bank.asset_generation };
        self.request_fact_count += 1;
        self.report.requests = self.request_facts[0..self.request_fact_count];
        var accepted: usize = 0;
        for (0..32) |_| {
            while (try self.session.pollReceipt()) |receipt| {
                try t.expectEqualDeep(ticket, receipt.ticket);
                switch (receipt.event) {
                    .accepted => |observation| {
                        accepted += 1; self.request_accepted += 1; self.report.request_accepted += 1;
                        self.request_facts[index].accepted_count += 1;
                        self.request_facts[index].accepted_control_tick = observation.control_tick;
                        self.request_facts[index].accepted_render_frame = observation.render_frame;
                    },
                    .terminal => |terminal| {
                        self.request_terminal += 1;
                        self.report.request_terminal += 1;
                        self.request_facts[index].terminal = @tagName(terminal);
                        self.request_facts[index].terminal_observed_frame = (try self.session.status()).frame;
                        try t.expectEqual(@as(usize, 1), accepted);
                        try t.expect(terminal == .executed);
                        try t.expectEqual(.executed, terminal.executed.outcome);
                        self.request_facts[index].effective_frame = terminal.executed.effective_frame;
                        return terminal.executed;
                    },
                }
            }
            try self.step();
        }
        return error.RequestNotExecutedWithinBudget;
    }
    pub fn start(self: *Host) !void {
        const submitted = (try self.session.status()).frame;
        self.entry_frame = (try self.waitRequest(try self.session.start(self.bank.?, if (self.active_combat) try music.MusicStateId.fromName("combat") else state), submitted)).effective_frame;
        for (0..3) |_| try self.step();
    }
    pub fn stop(self: *Host) !void {
        const submitted = (try self.session.status()).frame;
        _ = try self.waitRequest(try self.session.stop(self.bank.?), submitted);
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
        const ticket = if (stream) try self.session.prepareStream(previous, if (self.active_combat) self.combat.? else self.stream, if (self.active_combat) self.combat_actual.?.provider() else self.actual.provider()) else try self.session.preparePlain(previous, self.plain);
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
        self.report.stage_acknowledgements += 1;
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
    pub fn playStage(self: *Host, kind: @FieldType(StageFact, "kind")) !void {
        if (self.stage_count == self.stages.len) return error.StageFactBudgetExceeded;
        try self.start();
        const identity = try self.session.bindingIdentity();
        const snapshot = try self.session.snapshot();
        self.stages[self.stage_count] = .{ .kind = kind, .entry_frame = self.entry_frame,
            .compare_start_frame = (try self.session.status()).frame, .binding_serial = identity.binding_serial,
            .transport_epoch = identity.transport_epoch, .asset_generation = identity.bank.asset_generation,
            .bank_content_sha256 = std.fmt.bytesToHex(snapshot.bank_content_hash, .lower), .requested_music_frames = self.music_frames };
        const index = self.stage_count;
        self.stage_count += 1;
        self.report.stages = self.stages[0..self.stage_count];
        try t.expect(self.stages[index].compare_start_frame >= self.entry_frame + 512 and self.stages[index].compare_start_frame <= self.entry_frame + 2048);
        while ((try self.session.status()).frame < self.entry_frame + self.music_frames) {
            const frame = (try self.session.status()).frame;
            if (kind == .stream or kind == .combat_stream) {
                if (self.sfx == null and frame >= self.entry_frame + 24576) {
                    self.sfx = try self.session.postEvent(event_id);
                    self.report.sfx_instance = self.sfx;
                    self.report.sfx_start_frame = frame;
                    try t.expect((try self.session.status()).sfx_credit_held);
                }
                if (self.report.sfx_stop_frame == null and frame >= self.entry_frame + 57344) {
                    try self.session.stopEvent(self.sfx orelse return error.SfxNotStarted);
                    self.report.sfx_stop_frame = frame;
                }
            }
            try self.step();
            try self.drainCompletions();
        }
        self.stages[index].compare_end_frame = (try self.session.status()).frame;
        try t.expect(self.stages[index].compare_end_frame - self.entry_frame <= @as(u64, self.music_frames) + 255);
        try t.expect(self.stages[index].compare_end_frame - self.stages[index].compare_start_frame >= self.music_frames - 3000);
        self.stages[index].metrics = analyze(self.pcm[@as(usize, @intCast(self.stages[index].compare_start_frame * 2))..@as(usize, @intCast(self.stages[index].compare_end_frame * 2))]);
        if (kind == .stream or kind == .combat_stream) {
            try t.expect(self.report.sfx_start_frame != null and self.report.sfx_stop_frame != null);
            try t.expect(self.report.sfx_stop_frame.? - self.report.sfx_start_frame.? < 48000);
            self.report.sfx_completion_count = self.completionCount(self.sfx.?);
            try t.expect(self.report.sfx_completion_count == 1 and !(try self.session.status()).sfx_credit_held);
            const provider = if (self.active_combat) self.combat_actual.? else self.actual;
            try t.expect(provider.counts.binds == 1 and provider.counts.opened == 4 and provider.counts.read_attempts > 0);
        }
        try self.stop();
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
        try t.expect(!initial_loss.pending and !initial_loss.lost);
        for (0..64) |_| {
            if (self.ticket) |_| {
                const result = try self.session.pollStage(self.ticket.?);
                if (result != .preparing and result != .prepared) try self.ackStage();
            }
            while (try self.session.pollReceipt()) |_| {}
            try self.drainCompletions();
            const loss = try self.session.lossStatus();
            try t.expect(!loss.pending and !loss.lost);
            const d = try self.session.shutdownStatus();
            if (!(try self.session.lossStatus()).pending and d.control_drained and d.load_transactions == 0 and d.active_music_groups == 0 and d.retired_music_groups == 0 and d.sample_leases == 0 and d.provider_sources == 0 and !d.source_close_pending and self.ticket == null and (try self.session.status()).binding.?.current == null and !(try self.session.status()).sfx_credit_held) break;
            try self.step();
        }
        // A real join is required before final destruction. No future caller
        // remains on any facade lane, including the callback notification lane.
        try self.worker.join();
        self.report.worker_joined = true;
        const closed = try self.session.close();
        self.closed = true;
        self.report.session_closed = true;
        self.report.shutdown_sample_leases = closed.shutdown.sample_leases;
        self.report.shutdown_live_instances = closed.shutdown.live_instances;
        self.report.host_completion_dropped = closed.host_completion_loss.dropped_records;
        try t.expect(closed.shutdown.sample_leases == 0 and closed.shutdown.live_instances == 0 and closed.host_completion_loss.dropped_records == 0);
        try returned(self.actual);
        if (self.combat_actual) |provider| try returned(provider);
        self.observeProvider();
        try self.actual.destroy();
        self.report.provider_destroyed = true;
        if (self.combat_actual) |provider| {
            try provider.destroy();
            self.report.combat_provider_destroyed = true;
        }
    }
    pub fn observeProvider(self: *Host) void {
        if (!self.report.provider_destroyed) {
        self.report.provider_binds = self.actual.counts.binds;
        self.report.provider_unbound = self.actual.counts.unbound;
        self.report.provider_opened = self.actual.counts.opened;
        self.report.provider_closed = self.actual.counts.closed;
        self.report.provider_read_attempts = self.actual.counts.read_attempts;
        self.report.provider_live = self.actual.counts.live;
        }
        if (!self.report.combat_provider_destroyed) {
            if (self.combat_actual) |provider| {
                self.report.combat_provider_binds = provider.counts.binds;
                self.report.combat_provider_unbound = provider.counts.unbound;
                self.report.combat_provider_opened = provider.counts.opened;
                self.report.combat_provider_closed = provider.counts.closed;
                self.report.combat_provider_read_attempts = provider.counts.read_attempts;
                self.report.combat_provider_live = provider.counts.live;
            }
        }
        self.report.worker_calls = self.worker.calls;
        self.report.control_ticks = self.ticks;
        self.report.render_quanta = self.quanta;
    }
    // Failure never frees live facade/provider/source backing. Confirm Worker
    // join where possible, then let the failed process retain its allocations.
    pub fn retainFailure(self: *Host) void {
        self.worker.join() catch |err| {
            std.debug.print("owned stage demo retained Worker/backing: {s}\n", .{@errorName(err)});
        };
    }
};

fn digest(bytes: []const u8) [64]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    return std.fmt.bytesToHex(hash, .lower);
}
fn analyze(pcm: []const f32) Metrics {
    var metrics: Metrics = .{ .sample_count = pcm.len };
    var sum: f64 = 0;
    for (pcm) |sample| {
        if (!std.math.isFinite(sample)) { metrics.finite = false; continue; }
        const value: f64 = sample;
        metrics.peak = @max(metrics.peak, @abs(value));
        metrics.clipped_samples += @intFromBool(@abs(value) >= 1);
        metrics.nonzero_samples += @intFromBool(value != 0);
        sum += value * value;
    }
    if (pcm.len != 0) metrics.rms = @sqrt(sum / @as(f64, @floatFromInt(pcm.len)));
    return metrics;
}
fn createOutputDir(path: []const u8) !std.Io.Dir {
    if (path.len == 0 or path.len > 4096) return error.InvalidOutputPath;
    var components = std.fs.path.componentIterator(path);
    var parent = try std.Io.Dir.cwd().openDir(io, components.root() orelse ".", .{ .follow_symlinks = false });
    defer parent.close(io);
    var current = components.next() orelse return error.InvalidOutputPath;
    while (true) {
        if (std.mem.eql(u8, current.name, ".") or std.mem.eql(u8, current.name, "..")) return error.InvalidOutputPath;
        if (components.next()) |next| {
            const child = try parent.openDir(io, current.name, .{ .follow_symlinks = false });
            parent.close(io); parent = child; current = next;
        } else {
            try parent.createDir(io, current.name, .default_dir);
            return parent.openDir(io, current.name, .{ .follow_symlinks = false });
        }
    }
}
fn readInput(path: []const u8, limit: usize) ![]u8 {
    if (path.len == 0 or path.len > 4096) return error.InvalidInputPath;
    // Traverse every directory without following links; never reinterpret a
    // startup file as a runtime provider capability.
    var components = std.fs.path.componentIterator(path);
    var parent = try std.Io.Dir.cwd().openDir(io, components.root() orelse ".", .{ .follow_symlinks = false });
    defer parent.close(io);
    var current = components.next() orelse return error.InvalidInputPath;
    while (true) {
        if (std.mem.eql(u8, current.name, ".") or std.mem.eql(u8, current.name, "..")) return error.InvalidInputPath;
        if (components.next()) |next| {
            const child = try parent.openDir(io, current.name, .{ .follow_symlinks = false });
            parent.close(io); parent = child; current = next;
        } else {
            const file = try parent.openFile(io, current.name, .{ .follow_symlinks = false });
            defer file.close(io);
            const before = try file.stat(io);
            if (before.kind != .file or before.size > limit) return error.InvalidInputFile;
            var reader = file.reader(io, &.{});
            const probe_limit = try std.math.add(usize, limit, 1);
            const bytes = try reader.interface.allocRemaining(a, .limited(probe_limit));
            errdefer a.free(bytes);
            if (bytes.len > limit) return error.InvalidInputFile;
            const after = try file.stat(io);
            if (after.kind != .file or after.size != before.size or after.inode != before.inode or !std.meta.eql(after.mtime, before.mtime) or !std.meta.eql(after.ctime, before.ctime) or bytes.len != before.size) return error.InputChangedDuringRead;
            return bytes;
        }
    }
}
fn writeFresh(dir: std.Io.Dir, name: []const u8, bytes: []const u8, written: *usize) !Artifact {
    if (bytes.len > max_output_bytes or written.* > max_output_bytes - bytes.len) return error.OutputBudgetExceeded;
    const file = try dir.createFile(io, name, .{ .exclusive = true });
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
    try file.sync(io);
    written.* += bytes.len;
    return .{ .name = name, .bytes = bytes.len, .sha256 = digest(bytes) };
}
fn boundedJson(value: anytype, limit: usize) ![]u8 {
    const buffer = try a.alloc(u8, limit);
    defer a.free(buffer);
    var writer = std.Io.Writer.fixed(buffer);
    try std.json.Stringify.value(value, .{ .whitespace = .indent_2, .emit_null_optional_fields = true }, &writer);
    try writer.writeByte('\n');
    return a.dupe(u8, writer.buffered());
}
fn sfxSamples(bytes: []const u8) ![]f32 {
    try t.expect(bytes.len == 96044);
    try t.expect(std.mem.eql(u8, &digest(bytes), "046dbbfaa7b07e93fdbf79df7930be985b75ecf3535977121324e730062438a4"));
    try t.expect(std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..16], "WAVEfmt ") and std.mem.eql(u8, bytes[36..40], "data"));
    try t.expect(std.mem.readInt(u32, bytes[4..8], .little) == 96036);
    try t.expect(std.mem.readInt(u32, bytes[16..20], .little) == 16 and std.mem.readInt(u16, bytes[20..22], .little) == 1);
    try t.expect(std.mem.readInt(u16, bytes[22..24], .little) == 1 and std.mem.readInt(u32, bytes[24..28], .little) == 48000);
    try t.expect(std.mem.readInt(u32, bytes[28..32], .little) == 96000 and std.mem.readInt(u16, bytes[32..34], .little) == 2);
    try t.expect(std.mem.readInt(u16, bytes[34..36], .little) == 16 and std.mem.readInt(u32, bytes[40..44], .little) == 96000);
    const result = try a.alloc(f32, 48000);
    for (result, 0..) |*sample, i| sample.* = @as(f32, @floatFromInt(std.mem.readInt(i16, bytes[44 + i * 2 ..][0..2], .little))) / 32768.0;
    return result;
}
const source_names = [_][]const u8{ "explore-harmony", "explore-bass", "explore-motif", "explore-percussion" };
const source_hashes = [_][]const u8{
    "ede2f4f9a85951f7d8515d3a034b18204425479756712b253c177995d3252272",
    "3c88f75469ef251dba8d3c28440f208fc3724c66a2dfe32e00974c04c08c32af",
    "d3214c12e595629a583a1e42d48997a7c4b6fbc61dc40f71a83125b95d4b0545",
    "a1b477aff2fbf80769df5f4ee5c678e4a1de52724bcce77767715b0c39af91ec",
};
const combat_names = [_][]const u8{ "combat-harmony", "combat-bass", "combat-motif", "combat-percussion" };
const combat_hashes = [_][]const u8{
    "638c779b91c4af4f3f937a1a0ef26f0ec64fb2ec9e1a97ab4c6ebf57bd01a7b8",
    "7164a98b3c707ce0861284ab1b911dcec653a6732932be1948076260acbc857b",
    "70abf722d68b75321be9fea5a83ad2263591b402904148b0cf0ea3c14f8f2b16",
    "0a10675d160adf04fcc94d3ac8b8be90c5c391a53ea0c99599147d46c45f81e2",
};
fn inspectBanks(plain: []const u8, stream: []const u8, report: *Report, combat_bank: bool) !rt.virtual_voice.Admission {
    // Public explicit startup loader, not private module/owner access. The
    // runtime gets original bytes unchanged and revalidates its own guards.
    var first = try audio.assets.loadExplicit(io, a, .{ .compiled_music = plain });
    defer first.deinit();
    var second = try audio.assets.loadExplicit(io, a, .{ .compiled_music = stream });
    defer second.deinit();
    const banks = .{ &first.compiled_music, &second.compiled_music };
    inline for (banks, 0..) |loaded, bank_index| {
        const tables = loaded.tables;
        const is_combat = combat_bank and bank_index == 1;
        try t.expect(loaded.metadata.generation == (if (bank_index == 0) @as(u64, 200) else if (combat_bank) @as(u64, 202) else @as(u64, 201)));
        try t.expect(tables.platforms.len == 1 and loaded.metadata.profile == 0);
        try t.expect(tables.states.len == 1 and tables.segments.len == 1 and tables.themes.len == 1);
        try t.expect(tables.sounds.len == 4 and tables.layers.len == 4 and tables.fills.len == 0 and tables.transitions.len == 0 and tables.transition_paths.len == 0 and loaded.bus_graph == null);
        try t.expect(tables.states[0].key.id == try music.hashName(if (is_combat) "combat" else "explore"));
        try t.expect(tables.segments[0].key.id == try music.hashName(if (is_combat) "combat-loop" else "explore-loop"));
        try t.expect(tables.segments[0].frames == 384000 and tables.segments[0].loop_start == 0 and tables.segments[0].loop_end == 384000 and tables.segments[0].layers.count == 4);
        for (tables.layers) |layer| try t.expect(layer.required == 1 and layer.source_start == 0 and layer.gain_db == 0);
        for (tables.sounds, if (is_combat) combat_names else source_names, if (is_combat) combat_hashes else source_hashes) |sound, name, wanted_hash| {
            try t.expect(sound.key.id == try music.hashName(name));
            try t.expect(sound.frames == 384000 and sound.channels == 1 and sound.layout == .mono and sound.channel_mask == 4);
            if (bank_index == 0) {
                try t.expect(sound.storage == .resident and tables.codecs[sound.codec].kind == .pcm_f32le);
            } else {
                try t.expect(sound.storage == .streaming and tables.codecs[sound.codec].kind == .ogg_opus and sound.chunks.count > 0 and sound.seeks.count > 0);
            }
            const imported = tables.import_reports[sound.import_report];
            try t.expect(std.mem.eql(u8, &std.fmt.bytesToHex(imported.source_hash, .lower), wanted_hash));
            try t.expect(imported.source_format == .wav_integer and imported.source_frames == 384000 and imported.source_sample_rate == 48000 and imported.target_sample_rate == 48000 and imported.bypass == 1);
        }
    }
    const platform = first.compiled_music.tables.platforms[0];
    try t.expect(std.meta.eql(platform, second.compiled_music.tables.platforms[0]));
    try t.expect(std.meta.eql(platform.profile_hash, rt.virtual_voice.platformHash(platform)));
    try t.expect(std.mem.eql(u8, &std.fmt.bytesToHex(platform.profile_hash, .lower), "910d13ebf82ac075479f619e006b4a4c9497892db283e3bb2c04130bfc369caf"));
    try t.expect(platform.key.id == try music.hashName("lantern-owned-stage-v1"));
    try t.expect(!std.meta.eql(first.compiled_music.content_hash, second.compiled_music.content_hash));
    report.platform_id = platform.key.id;
    report.platform_profile_sha256 = std.fmt.bytesToHex(platform.profile_hash, .lower);
    // Public owned session reserves the fixed release Service; admission must agree.
    try t.expect(platform.resident_limit_bytes == rt.streaming.release_profile.resident_limit_bytes);
    report.resident_limit_bytes = platform.resident_limit_bytes;
    report.plain_content_sha256 = std.fmt.bytesToHex(first.compiled_music.content_hash, .lower);
    report.stream_content_sha256 = std.fmt.bytesToHex(second.compiled_music.content_hash, .lower);
    return rt.virtual_voice.admitWithPlatform(platform, .{
        .platform_id = platform.key.id, .platform_hash = platform.profile_hash,
        .segment_resident_limit_bytes = platform.resident_limit_bytes,
        .max_real_voices = 8, .max_virtual_voices = 0, .max_groups = 8, .max_stingers = 0,
        .resident_budget_bytes = 64 * 1024 * 1024, .stream_budget_bytes = 192 * 1024 * 1024,
    });
}
const Inputs = struct {
    plain: ?[]u8 = null, stream: ?[]u8 = null, combat: ?[]u8 = null, script: ?[]u8 = null,
    sfx_wav: ?[]u8 = null, sfx_pcm: ?[]f32 = null,
    fn release(self: *Inputs) void {
        if (self.plain) |v| a.free(v);
        if (self.stream) |v| a.free(v);
        if (self.combat) |v| a.free(v);
        if (self.script) |v| a.free(v);
        if (self.sfx_wav) |v| a.free(v);
        if (self.sfx_pcm) |v| a.free(v);
        self.* = .{};
    }
};
const Args = struct { combat: ?[]const u8 = null, plain: []const u8, stream: []const u8, sfx: []const u8, script: []const u8, output: []const u8 };
fn run(args: Args, inputs: *Inputs, report: *Report, pcm: []f32, host_out: *?*Host) !void {
    inputs.plain = try readInput(args.plain, max_bank_bytes);
    inputs.stream = try readInput(args.stream, max_bank_bytes);
    if (args.combat) |path| {
        report.schema = "bugu.sme.owned-stream-stage-report/v2";
        report.scene = "explore-combat-stopped";
        report.scope = "bounded_lantern_stopped_explore_combat_offline";
        report.source_material = "example project explore and combat four independent stems each; stinger-resolve independent looping SFX only during combat";
        inputs.combat = try readInput(path, max_bank_bytes);
        report.combat_bank_sha256 = digest(inputs.combat.?);
    }
    inputs.script = try readInput(args.script, max_script_bytes);
    inputs.sfx_wav = try readInput(args.sfx, 96044);
    report.plain_bank_sha256 = digest(inputs.plain.?);
    report.stream_bank_sha256 = digest(inputs.stream.?);
    report.script_sha256 = digest(inputs.script.?);
    report.sfx_wav_sha256 = digest(inputs.sfx_wav.?);
    const parsed = try std.json.parseFromSlice(Script, a, inputs.script.?, .{ .allocate = .alloc_always, .ignore_unknown_fields = false, .max_value_len = max_script_bytes });
    defer parsed.deinit();
    try parsed.value.validate(args.combat != null);
    inputs.sfx_pcm = try sfxSamples(inputs.sfx_wav.?);
    const admission = try inspectBanks(inputs.plain.?, inputs.stream.?, report, false);
    if (inputs.combat) |bytes| {
        var checked: Report = .{};
        _ = try inspectBanks(inputs.plain.?, bytes, &checked, true);
        report.combat_content_sha256 = checked.stream_content_sha256;
        try t.expect(!std.mem.eql(u8, &report.stream_content_sha256, &checked.stream_content_sha256));
    }
    const host = try Host.create(inputs.plain.?, inputs.stream.?, inputs.combat, admission, inputs.sfx_pcm.?, report, pcm);
    host_out.* = host;
    const same_session = host.session;
    try host.load();
    try host.playStage(.plain_initial);
    const first = try host.unload();
    try t.expect(host.actual.counts.bind_attempts == 0 and host.actual.counts.open_attempts == 0);
    _ = try host.commit(first, true);
    try host.playStage(if (args.combat != null) .explore_stream else .stream);
    var previous = try host.unload();
    try returned(host.actual);
    if (host.combat_actual) |provider| {
        try t.expect(host.actual.counts.binds == 1 and host.actual.counts.opened == 4 and host.actual.counts.closed == 4 and host.actual.counts.unbound == 1 and host.actual.counts.read_attempts > 0);
        try returned(provider);
        try t.expect(provider.counts.binds == 0 and provider.counts.opened == 0 and provider.counts.bind_attempts == 0 and provider.counts.open_attempts == 0);
        report.provider_handoff = .{ .explore_closed = host.actual.counts.closed, .explore_unbound = host.actual.counts.unbound,
            .explore_live = host.actual.counts.live, .explore_binding_idle = host.actual.binding == null,
            .combat_binds_before = provider.counts.binds, .combat_opened_before = provider.counts.opened,
            .at_frame = (try host.session.status()).frame };
        const stale_explore = previous.bank;
        host.active_combat = true;
        _ = try host.commit(previous, true);
        // checkBank precedes submission: this exact stale-ref rejection creates
        // no request/receipt and does not change the eight ordinary requests.
        const before_rejection = try host.session.status();
        try t.expectError(error.StaleAssetGeneration, host.session.start(stale_explore, state));
        try t.expect((try host.session.pollReceipt()) == null);
        const after_rejection = try host.session.status();
        try t.expect(before_rejection.frame == after_rejection.frame and before_rejection.render_calls == after_rejection.render_calls);
        report.provider_handoff.?.old_bank_rejected = true;
        try host.playStage(.combat_stream);
        previous = try host.unload();
        try returned(provider);
        host.active_combat = false;
    }
    _ = try host.commit(previous, false);
    try host.playStage(.plain_return);
    _ = try host.unload();
    report.same_session = host.session == same_session;
    try t.expect(report.same_session and report.request_accepted == report.request_terminal and report.request_accepted == (if (args.combat != null) @as(usize, 8) else 6));
    try t.expect(report.stage_acknowledgements == (if (args.combat != null) @as(usize, 3) else 2));
}
const BudgetShellAllocator = std.heap.DebugAllocator(.{ .safety = true });
const BudgetOwner = struct { shell: *BudgetShellAllocator, budget: *Budget };
const budget_external_bytes = @sizeOf(Budget) + @sizeOf(BudgetShellAllocator);
fn createBudgetOwner() !BudgetOwner {
    // Both remain heap-lived on uncertain Worker custody. The explicit debug
    // owner checks the Budget shell; Budget.used checks its page-backed payload.
    const shell = try std.heap.page_allocator.create(BudgetShellAllocator);
    errdefer std.heap.page_allocator.destroy(shell);
    shell.* = .init;
    const budget = shell.allocator().create(Budget) catch |err| {
        _ = shell.deinit(); // no shell allocation or users were published
        return err;
    };
    budget.* = Budget.init(std.heap.page_allocator, budget_external_bytes);
    return .{ .shell = shell, .budget = budget };
}
fn releaseKnownBudget(owner: BudgetOwner) !void {
    // Called after inner return and all artifact-buffer defers. A baseline
    // payload balance proves no allocated Host/backing remains; normal success
    // also proves actual Worker join/session close/provider destruction.
    if (owner.budget.used.load(.acquire) != budget_external_bytes) return error.DemoPayloadAllocatorLeak;
    owner.shell.allocator().destroy(owner.budget);
    const allocation_check = owner.shell.deinit();
    std.heap.page_allocator.destroy(owner.shell);
    if (allocation_check != .ok) return error.DemoAllocatorLeak;
}
fn execute(init: std.process.Init, args: Args) !bool {
    const owner = try createBudgetOwner();
    // A failed inner call can reclaim only a proven empty payload. In this
    // host, unresolved users retain the allocated Host/backing, so a nonempty
    // balance keeps both heap objects alive. Never release unconditionally.
    const passed = executeWithBudget(init, args, owner.budget) catch |err| {
        if (owner.budget.used.load(.acquire) == budget_external_bytes) try releaseKnownBudget(owner);
        return err;
    };
    if (!passed) {
        if (owner.budget.used.load(.acquire) == budget_external_bytes) try releaseKnownBudget(owner);
        return false;
    }
    try releaseKnownBudget(owner);
    return true;
}
fn executeWithBudget(init: std.process.Init, args: Args, budget: *Budget) !bool {
    io = init.io;
    a = budget.allocator();
    const output = try createOutputDir(args.output);
    defer output.close(io);
    var report: Report = .{};
    if (args.combat != null) {
        report.schema = "bugu.sme.owned-stream-stage-report/v2";
        report.scene = "explore-combat-stopped";
        report.scope = "bounded_lantern_stopped_explore_combat_offline";
    }
    var inputs: Inputs = .{};
    const pcm = try a.alloc(f32, @as(usize, max_frames) * 2);
    var host: ?*Host = null;
    run(args, &inputs, &report, pcm, &host) catch |err| { report.error_name = @errorName(err); };
    if (host) |value| {
        value.finish() catch |err| {
            report.cleanup_error = @errorName(err);
            value.retainFailure();
        };
        if ((!report.provider_destroyed or (args.combat != null and !report.combat_provider_destroyed)) and report.worker_joined) value.observeProvider();
    }
    const rendered = pcm[0..@as(usize, @intCast(report.rendered_frames * 2))];
    report.metrics = analyze(rendered);
    if (!report.metrics.finite or report.metrics.clipped_samples != 0 or report.metrics.rms < 0.00001) {
        if (report.error_name == null) report.error_name = "PcmQualityFailed";
    }
    report.requested_allocator_peak_before_artifact_bytes = budget.peak.load(.acquire);
    const passed = report.error_name == null and report.cleanup_error == null and report.stages.len == (if (args.combat != null) @as(usize, 4) else 3) and (args.combat == null or report.combat_provider_destroyed) and report.worker_joined and report.session_closed and report.provider_destroyed and report.shutdown_sample_leases == 0 and report.shutdown_live_instances == 0;
    report.result = if (passed) "passed" else "failed";
    var artifacts: [3]Artifact = undefined;
    var artifact_count: usize = 0;
    var written: usize = 0;
    if (inputs.script) |script| {
        artifacts[artifact_count] = try writeFresh(output, "input-script.json", script, &written);
        artifact_count += 1;
    }
    if (report.metrics.finite) {
        const buffer = try a.alloc(u8, @as(usize, max_frames) * 4 + 128);
        defer a.free(buffer);
        var writer = std.Io.Writer.fixed(buffer);
        try audio.device.writeWavHeader(&writer, @intCast(report.rendered_frames), 48000, audio.device.channel_layout.stereo);
        try audio.device.writeWavSamples(&writer, rendered);
        const artifact = try writeFresh(output, "output.wav", writer.buffered(), &written);
        report.output_sha256 = artifact.sha256;
        artifacts[artifact_count] = artifact;
        artifact_count += 1;
    }
    report.artifacts = artifacts[0..artifact_count];
    const report_bytes = try boundedJson(report, max_report_bytes);
    defer a.free(report_bytes);
    artifacts[artifact_count] = try writeFresh(output, "report.json", report_bytes, &written);
    artifact_count += 1;
    const manifest = try boundedJson(.{ .schema = "bugu.sme.owned-stream-stage-artifacts/v1", .result = report.result,
        .files = artifacts[0..artifact_count], .listed_bytes = written, .output_budget_bytes = max_output_bytes, .self_hash_excluded = true }, 65536);
    defer a.free(manifest);
    _ = try writeFresh(output, "artifacts.json", manifest, &written);
    // If cleanup failed keep every possibly reachable object/backing alive.
    // Successful close/join permits real source and host storage reclamation.
    if (report.session_closed and report.provider_destroyed and (args.combat == null or report.combat_provider_destroyed) and report.worker_joined) {
        if (host) |value| a.destroy(value);
        inputs.release();
        a.free(pcm);
    }
    return passed;
}
// Exact negative CLI only: one deliberately retained Budget shell proves that
// the same explicit deinit check used by normal success returns an error. No
// files, input, Worker/provider, PCM payload or global allocator mode is used.
fn checkAllocatorLeakExit() !void {
    const owner = try createBudgetOwner();
    _ = try owner.shell.allocator().create(Budget);
    try releaseKnownBudget(owner);
    return error.ExpectedAllocatorLeakNotDetected;
}
// Narrow startup-I/O regression mode: no Host, Worker, provider, or audio render.
fn checkInputBoundaries(init: std.process.Init, path: []const u8) !void {
    io = init.io;
    var budget = Budget.init(std.heap.page_allocator, 0);
    a = budget.allocator();
    const Case = struct {
        name: []const u8,
        file: []const u8,
        file_bytes: usize,
        read_bytes: ?usize,
        expected_error: ?[]const u8,
        actual_error: ?[]const u8,
        result: []const u8 = "passed",
    };
    const names = [_][]const u8{ "cap_minus_one", "cap", "cap_plus_one", "truncated_header" };
    const files = [_][]const u8{ "cap-minus-one.bin", "cap.bin", "cap-plus-one.bin", "truncated.wav" };
    const payloads = [_][]const u8{ "1234567", "12345678", "123456789", "RIFF" };
    var cases: [4]Case = undefined;
    // Reuse the real fresh-directory/no-symlink path policy. Leave evidence in
    // this directory on success or failure; never overwrite existing files.
    {
        const dir = try createOutputDir(path);
        defer dir.close(io);
        var written: usize = 0;
        for (names, files, payloads, 0..) |name, file_name, payload, index| {
            _ = try writeFresh(dir, file_name, payload, &written);
            {
                const full_path = try std.fs.path.join(a, &.{ path, file_name });
                defer a.free(full_path);
                if (index == 2) {
                    if (readInput(full_path, 8)) |unexpected| {
                        a.free(unexpected);
                        return error.BoundaryExpectedRejection;
                    } else |err| {
                        if (err != error.InvalidInputFile) return err;
                        cases[index] = .{ .name = name, .file = file_name, .file_bytes = payload.len, .read_bytes = null, .expected_error = "InvalidInputFile", .actual_error = @errorName(err) };
                    }
                } else {
                    const bytes = try readInput(full_path, 8);
                    defer a.free(bytes);
                    if (!std.mem.eql(u8, bytes, payload)) return error.BoundaryBytesMismatch;
                    if (index == 3) {
                        // Exercise the actual production header/length gate,
                        // not a substitute parser or an arbitrary-error pass.
                        if (sfxSamples(bytes)) |unexpected| {
                            a.free(unexpected);
                            return error.BoundaryExpectedRejection;
                        } else |err| {
                            if (err != error.DemoContractFailed) return err;
                            cases[index] = .{ .name = name, .file = file_name, .file_bytes = payload.len, .read_bytes = bytes.len, .expected_error = "DemoContractFailed", .actual_error = @errorName(err) };
                        }
                    } else cases[index] = .{ .name = name, .file = file_name, .file_bytes = payload.len, .read_bytes = bytes.len, .expected_error = null, .actual_error = null };
                }
            }
            if (budget.used.load(.acquire) != 0) return error.BoundaryAllocatorLeak;
        }
        if (written != 28) return error.BoundaryPayloadMismatch;
    }
    // Serialize into a fixed stack buffer after all owned allocations and file
    // handles are released; stdout itself does not use the scoped allocator.
    var json_buffer: [64 * 1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&json_buffer);
    try std.json.Stringify.value(.{
        .schema = "bugu.sme.input-boundaries/v1",
        .tool = "owned_stream_stage_demo",
        .result = "passed",
        .limit_bytes = @as(usize, 8),
        .payload_bytes = @as(usize, 28),
        .allocator_live_bytes = budget.used.load(.acquire),
        .allocator_scope = "selfcheck requested-byte allocator only; excludes process RSS",
        .cases = cases,
    }, .{ .emit_null_optional_fields = true }, &writer);
    try writer.writeByte('\n');
    if (budget.used.load(.acquire) != 0) return error.BoundaryAllocatorLeak;
    try std.Io.File.stdout().writeStreamingAll(io, writer.buffered());
}
pub fn main(init: std.process.Init) void {
    var args = std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa) catch std.process.exit(2);
    defer args.deinit();
    _ = args.skip();
    // The boundary mode must be the entire command, not a permissive global
    // flag mixed into the normal offline demo arguments.
    var next_arg = args.next();
    if (next_arg) |first_arg| {
        if (std.mem.eql(u8, first_arg, "--check-allocator-leak-exit")) {
            if (args.next() != null) std.process.exit(2);
            checkAllocatorLeakExit() catch |err| {
                std.debug.print("allocator leak exit check: {s}\n", .{@errorName(err)});
                std.process.exit(1);
            };
            std.process.exit(3);
        }
        if (std.mem.eql(u8, first_arg, "--check-input-boundaries")) {
            const directory = args.next() orelse std.process.exit(2);
            if (args.next() != null) std.process.exit(2);
            checkInputBoundaries(init, directory) catch |err| {
                std.debug.print("input boundary check failed: {s}\n", .{@errorName(err)});
                std.process.exit(1);
            };
            return;
        }
    }
    var plain: ?[]const u8 = null; var stream: ?[]const u8 = null; var combat: ?[]const u8 = null;
    var sfx: ?[]const u8 = null; var script: ?[]const u8 = null; var output: ?[]const u8 = null;
    var offline = false; var invalid = false;
    while (next_arg) |arg| : (next_arg = args.next()) {
        if (std.mem.eql(u8, arg, "--offline") and !offline) offline = true
        else if (std.mem.eql(u8, arg, "--plain-bank") and plain == null) plain = args.next() orelse { invalid = true; break; }
        else if (std.mem.eql(u8, arg, "--stream-bank") and stream == null) stream = args.next() orelse { invalid = true; break; }
        else if (std.mem.eql(u8, arg, "--combat-bank") and combat == null) combat = args.next() orelse { invalid = true; break; }
        else if (std.mem.eql(u8, arg, "--sfx-wav") and sfx == null) sfx = args.next() orelse { invalid = true; break; }
        else if (std.mem.eql(u8, arg, "--script") and script == null) script = args.next() orelse { invalid = true; break; }
        else if (std.mem.eql(u8, arg, "--output-dir") and output == null) output = args.next() orelse { invalid = true; break; }
        else { invalid = true; break; }
    }
    if (invalid or !offline or plain == null or stream == null or sfx == null or script == null or output == null) {
        std.debug.print("Usage: sme-owned-stream-stage-demo --offline --plain-bank <compiled> --stream-bank <compiled> [--combat-bank <compiled-v2-scene>] --sfx-wav <original-stinger-resolve.wav> --script <script-v1.json> --output-dir <fresh-directory>\n", .{});
        std.process.exit(2);
    }
    const passed = execute(init, .{ .combat = combat, .plain = plain.?, .stream = stream.?, .sfx = sfx.?, .script = script.?, .output = output.? }) catch |err| {
        std.debug.print("owned-stage demo failed: {s}; preserve partial artifacts\n", .{@errorName(err)});
        std.process.exit(1);
    };
    if (!passed) { std.debug.print("owned-stage demo failed; inspect report and partial WAV\n", .{}); std.process.exit(1); }
    std.Io.File.stdout().writeStreamingAll(init.io, "sme-owned-stream-stage-demo: PASS (bounded execution; independent oracle required)\n") catch std.process.exit(1);
}

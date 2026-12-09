//! Bounded opaque Lantern streaming DIRECT linear crossfade. Source-only candidate.
//! One bank and real Worker/memory provider; full overlap requires independent PCM oracle.
const std = @import("std");
const audio = @import("bugu_audio");
const music = audio.music;
const rt = audio.runtime;
const Session = music.OwnedStreamStageSessionV1;
const quantum: u32 = 256;
const max_frames: u32 = 393216;
const max_render_quanta: usize = max_frames / quantum;
const max_worker_calls: usize = 4096;
const max_control_ticks: usize = 8192;
const max_bank_bytes: usize = 16 * 1024 * 1024;
const max_report_bytes: usize = 1024 * 1024;
const max_output_bytes: usize = 4 * 1024 * 1024;
const configuration: music.MusicRuntimeConfigV1 = .{ .kind = .offline, .control_driver = .integrated, .quantum_frames = quantum, .streaming_reservation = .release_profile };
var io: std.Io = undefined;
var a: std.mem.Allocator = undefined;
const source_state = music.MusicStateId.fromName("explore") catch unreachable;
const target_state = music.MusicStateId.fromName("combat") catch unreachable;
const transition_ids = [_]u64{ music.hashName("explore-to-combat") catch unreachable, music.hashName("explore-to-tension") catch unreachable };
const context_key = music.MusicContextId.fromName("stream-choice") catch unreachable;
const fade_frames: u32 = 6000;
const Metrics = struct { sample_count: usize = 0, finite: bool = true, peak: f64 = 0, rms: f64 = 0, clipped_samples: usize = 0, nonzero_samples: usize = 0 };
const Artifact = struct { name: []const u8, bytes: usize, sha256: [64]u8 };
const StageFact = struct { entry_frame: u64, compare_start_frame: u64, compare_end_frame: u64 = 0, segment_id: u64, asset_generation: u64, transport_epoch: u64 };
const RequestFact = struct {
    request_id: u64,
    operation: enum { start, context, state, stop },
    submitted_frame: u64,
    bank_context: u64,
    asset_generation: u64,
    accepted_count: usize = 0,
    accepted_control_tick: ?u64 = null,
    accepted_render_frame: ?u64 = null,
    terminal: ?[]const u8 = null,
    terminal_observed_frame: ?u64 = null,
    effective_frame: ?u64 = null,
    input_order: ?u64 = null,
};
const Report = struct {
    schema: []const u8 = "bugu.sme.owned-stream-selector-crossfade-report/v1",
    result: []const u8 = "failed",
    error_name: ?[]const u8 = null,
    cleanup_error: ?[]const u8 = null,
    overlap_start_frame: ?u64 = null,
    overlap_frames: u32 = fade_frames,
    peak_music_instances: u32 = 0,
    peak_stream_windows: u32 = 0,
    outgoing_retired_observed_frame: ?u64 = null,
    retired_groups_at_onset: u32 = 0,
    provider_binds: usize = 0,
    provider_unbound: usize = 0,
    provider_opened: usize = 0,
    provider_closed: usize = 0,
    provider_read_attempts: usize = 0,
    provider_live: usize = 0,
    provider_destroyed: bool = false,
    bank_sha256: [64]u8 = @splat('0'),
    content_sha256: [64]u8 = @splat('0'),
    platform_profile_sha256: [64]u8 = @splat('0'),
    output_sha256: ?[64]u8 = null,
    rendered_frames: u64 = 0,
    sample_rate: u32 = 48000,
    channels: u32 = 2,
    same_bank: bool = false,
    same_session: bool = false,
    source_stage: ?StageFact = null,
    target_stage: ?StageFact = null,
    context_value: bool = false,
    context_applied: bool = false,
    requests: []const RequestFact = &.{},
    request_accepted: usize = 0,
    request_terminal: usize = 0,
    worker_started: bool = false,
    worker_joined: bool = false,
    session_closed: bool = false,
    // Zero-valued counters below are not observations until real close returns.
    shutdown_resources_observed: bool = false,
    shutdown_sample_leases: u64 = 0,
    shutdown_live_instances: u64 = 0,
    host_completion_dropped: u64 = 0,
    cleanup_stage: []const u8 = "not_started",
    sfx_absence_observed: bool = false,
    host_completions: []const rt.Completion = &.{},
    host_completion_count: usize = 0,
    host_completion_observation_complete: bool = false,
    host_completion_capacity_reached: bool = false,
    host_completion_loss_exhausted: bool = false,
    worker_calls: usize = 0,
    control_ticks: usize = 0,
    render_quanta: usize = 0,
    requested_allocator_peak_before_artifact_bytes: usize = 0,
    requested_allocator_limit_bytes: usize = 512 * 1024 * 1024,
    allocator_observation: []const u8 = "requested bytes before artifacts; excludes native allocator, stacks, OS and RSS",
    max_render_frames: u32 = max_frames,
    max_worker_calls: usize = 4096,
    max_control_ticks: usize = 8192,
    output_budget_bytes: usize = max_output_bytes,
    wall_budget_seconds: u32 = 120,
    metrics: Metrics = .{},
    oracle_scope: []const u8 = "independent original-bank PCM required; all 6000 overlap frames plus stable windows; not full replay or realtime qualification",
};
const t = struct {
    fn expect(ok: bool) !void {
        if (!ok) return error.DemoContractFailed;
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
};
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
        return self.backing.rawAlloc(len, alignment, ra) orelse blk: {
            self.release(len);
            break :blk null;
        };
    }
    fn resize(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) bool {
        const self: *Budget = @ptrCast(@alignCast(raw));
        const growth = len -| memory.len;
        if (!self.reserve(growth)) return false;
        if (!self.backing.rawResize(memory, alignment, len, ra)) {
            self.release(growth);
            return false;
        }
        self.release(memory.len -| len);
        return true;
    }
    fn remap(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(raw));
        const growth = len -| memory.len;
        if (!self.reserve(growth)) return null;
        const result = self.backing.rawRemap(memory, alignment, len, ra) orelse {
            self.release(growth);
            return null;
        };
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
    pub fn begin() Deadline {
        return .{ .start = std.Io.Clock.awake.now(io) };
    }
    pub fn expired(self: Deadline) bool {
        return self.start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds >= 5 * std.time.ns_per_s;
    }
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
    pub fn start(self: *Worker) !void {
        self.thread = try std.Thread.spawn(.{}, Worker.run, .{self});
    }
    pub fn run(self: *Worker) void {
        self.thread_id.store(@intCast(std.Thread.getCurrentId()), .release);
        defer self.finished.store(true, .release);
        var done: usize = 0;
        while (true) {
            const requested = self.request.load(.acquire);
            if (requested != done) {
                self.failure = null;
                self.worked = self.session.workerOne() catch |err| blk: {
                    self.failure = err;
                    break :blk false;
                };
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
    pub fn one(self: *Worker) !bool {
        return self.finishOne(try self.beginOne());
    }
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

fn digest(bytes: []const u8) [64]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    return std.fmt.bytesToHex(hash, .lower);
}
fn analyze(pcm: []const f32) Metrics {
    var metrics: Metrics = .{ .sample_count = pcm.len };
    var sum: f64 = 0;
    for (pcm) |sample| {
        if (!std.math.isFinite(sample)) {
            metrics.finite = false;
            continue;
        }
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
            parent.close(io);
            parent = child;
            current = next;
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
            parent.close(io);
            parent = child;
            current = next;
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

fn checkAllocatorLeakExit() !void {
    const owner = try createBudgetOwner();
    _ = try owner.shell.allocator().create(Budget);
    try releaseKnownBudget(owner);
    return error.ExpectedAllocatorLeakNotDetected;
}

const Host = struct {
    session: *Session,
    worker: Worker,
    provider: *music.BankSourceProviderV2,
    report: *Report,
    pcm: []f32,
    bank: ?music.MusicBankRefV1 = null,
    load_ticket: ?music.MusicLoadTicketV1 = null,
    worker_custody_clear: bool = false,
    requests: [4]RequestFact = undefined,
    request_count: usize = 0,
    started: @TypeOf(std.Io.Clock.awake.now(io)),
    ticks: usize = 0,
    quanta: usize = 0,
    output: [quantum * 2]f32 = undefined,
    shutdown_started: bool = false,
    completions: [128]rt.Completion = undefined,
    completion_count: usize = 0,
    fn create(bytes: []const u8, admission: rt.virtual_voice.Admission, report: *Report, pcm: []f32) !*Host {
        const self = try a.create(Host);
        errdefer a.destroy(self);
        // This facade requires a startup-owned event sample. It is never posted
        // here and is not source music or an imitation of a Lantern recording.
        const provider = try music.BankSourceProviderV2.create(a, bytes, .{});
        errdefer provider.destroy() catch unreachable;
        try t.expect(provider.stream_count == 12);
        const session = try Session.createSelectorStreamCrossfadeV1(a, configuration, admission, .{ .event_id = 17, .mono_48k_samples = &.{0} }, transition_ids);
        self.* = .{ .session = session, .worker = .{ .session = session }, .provider = provider, .report = report, .pcm = pcm, .started = std.Io.Clock.awake.now(io) };
        return self;
    }
    fn tick(self: *Host) !void {
        if (self.started.durationTo(std.Io.Clock.awake.now(io)).nanoseconds >= 120 * std.time.ns_per_s) return error.FixedCaseWallBudgetExceeded;
        if (self.ticks >= max_control_ticks) return error.FixedControlBudgetExceeded;
        self.ticks += 1;
        _ = try self.session.controlTick(rt.max_control_drain);
    }
    fn step(self: *Host) !void {
        if (self.worker.thread != null) {
            // Supply active stems plus target prefetch before advancing audio.
            // The existing global Worker/time/frame budgets remain unchanged.
            for (0..8) |_| {
                if (!try self.worker.one()) break;
            }
        } else {
            // Only the known spawn-failure shutdown path has no Worker. No
            // load was submitted and no Worker operation is impersonated.
            try t.expect(self.shutdown_started and !self.report.worker_started and self.load_ticket == null and self.bank == null);
        }
        try self.tick();
        if (self.quanta >= max_render_quanta) return error.FixedFrameBudgetExceeded;
        try t.expect(!(try self.session.lossStatus()).lost);
        try t.expect((try self.session.status()).frame == self.report.rendered_frames);
        try self.session.renderInto(&self.output, quantum);
        const offset: usize = @intCast(self.report.rendered_frames * 2);
        @memcpy(self.pcm[offset..][0 .. quantum * 2], &self.output);
        self.report.rendered_frames += quantum;
        self.quanta += 1;
        try t.expect((try self.session.status()).frame == self.report.rendered_frames);
        try self.tick();
        const resources = try self.session.shutdownStatus();
        self.report.peak_music_instances = @max(self.report.peak_music_instances, resources.live_instances);
        self.report.peak_stream_windows = @max(self.report.peak_stream_windows, resources.prepared_stream_windows);
        try t.expect(resources.live_instances <= 8 and resources.prepared_stream_windows <= 8);
    }
    fn load(self: *Host, bytes: []const u8) !void {
        const ticket = try self.session.loadDirectStreamCrossfade(bytes, self.provider.provider());
        self.load_ticket = ticket;
        for (0..48) |_| {
            _ = try self.worker.one();
            const loaded = try self.session.pollLoad(ticket);
            if (loaded == .ready) {
                self.bank = loaded.ready.bank;
                try self.session.acknowledgeLoad(ticket);
                self.load_ticket = null;
                try t.expect(self.provider.counts.binds == 1 and self.provider.counts.opened == 12 and self.provider.counts.live == 12);
                return;
            }
            try t.expect(loaded == .pending);
            try self.tick();
        }
        return error.LoadNotReadyWithinBudget;
    }
    fn waitRequest(self: *Host, ticket: music.MusicRequestTicketV1, operation: @FieldType(RequestFact, "operation"), submitted: u64) !?music.PhaseReceipt {
        if (self.request_count == self.requests.len) return error.RequestFactBudgetExceeded;
        const index = self.request_count;
        self.requests[index] = .{ .request_id = ticket.request_id, .operation = operation, .submitted_frame = submitted, .bank_context = ticket.bank.context, .asset_generation = ticket.bank.asset_generation };
        self.request_count += 1;
        self.report.requests = self.requests[0..self.request_count];
        for (0..max_render_quanta) |_| {
            while (try self.session.pollReceipt()) |receipt| {
                try t.expectEqualDeep(ticket, receipt.ticket);
                const recorded = &self.requests[index];
                switch (receipt.event) {
                    .accepted => |accepted| {
                        recorded.accepted_count += 1;
                        self.report.request_accepted += 1;
                        recorded.accepted_control_tick = accepted.control_tick;
                        recorded.accepted_render_frame = accepted.render_frame;
                    },
                    .terminal => |terminal| {
                        try t.expect(recorded.accepted_count == 1);
                        self.report.request_terminal += 1;
                        recorded.terminal = @tagName(terminal);
                        recorded.terminal_observed_frame = (try self.session.status()).frame;
                        try t.expect((try self.session.pollReceipt()) == null);
                        if (operation == .context) {
                            try t.expect(terminal == .control_applied);
                            recorded.effective_frame = terminal.control_applied.render_frame;
                            recorded.input_order = terminal.control_applied.input_order;
                            self.report.context_applied = true;
                            return null;
                        }
                        try t.expect(terminal == .executed and terminal.executed.outcome == .executed);
                        recorded.effective_frame = terminal.executed.effective_frame;
                        return terminal.executed;
                    },
                }
            }
            try self.step();
        }
        return error.RequestNotExecutedWithinBudget;
    }
    fn stage(self: *Host, phase: music.PhaseReceipt) !StageFact {
        const snapshot = try self.session.snapshot();
        return .{ .entry_frame = phase.effective_frame, .compare_start_frame = phase.effective_frame + 1024, .segment_id = snapshot.committed_segment.value(), .asset_generation = self.bank.?.asset_generation, .transport_epoch = snapshot.transport_epoch };
    }
    fn play(self: *Host) !void {
        const original_session = self.session;
        const original_bank = self.bank.?;
        const initial_binding = try self.session.bindingIdentity();
        const start_frame = (try self.session.status()).frame;
        const start_phase = (try self.waitRequest(try self.session.start(original_bank, source_state), .start, start_frame)).?;
        self.report.source_stage = try self.stage(start_phase);
        try t.expect(self.report.source_stage.?.segment_id == try music.hashName("explore-loop"));
        while (self.report.rendered_frames < start_phase.effective_frame + 49152) try self.step();
        const before_context = try self.session.snapshot();
        _ = try self.waitRequest(try self.session.setStreamCrossfadeContextBool(original_bank, context_key, self.report.context_value), .context, self.report.rendered_frames);
        const after_context = try self.session.snapshot();
        try t.expect(before_context.committed_segment == after_context.committed_segment and before_context.transport_epoch == after_context.transport_epoch);
        const target_phase = (try self.waitRequest(try self.session.requestStreamCrossfadeState(original_bank, target_state), .state, self.report.rendered_frames)).?;
        self.report.target_stage = try self.stage(target_phase);
        try t.expect(target_phase.effective_frame == start_phase.effective_frame + 96000);
        try t.expect(self.report.target_stage.?.segment_id == try music.hashName(if (self.report.context_value) "tension-loop" else "combat-loop"));
        self.report.overlap_start_frame = target_phase.effective_frame;
        self.report.source_stage.?.compare_end_frame = target_phase.effective_frame;
        // The target receipt is onset, not outgoing retirement. Keep rendering
        // every overlap frame and record a distinct real drain observation.
        const onset_drain = try self.session.shutdownStatus();
        self.report.retired_groups_at_onset = onset_drain.retired_music_groups;
        try t.expect(onset_drain.retired_music_groups > 0);
        self.report.target_stage.?.compare_start_frame = target_phase.effective_frame + fade_frames;
        while (self.report.rendered_frames < target_phase.effective_frame + fade_frames) try self.step();
        for (0..32) |_| {
            const drained = try self.session.shutdownStatus();
            if (drained.retired_music_groups == 0 and drained.active_music_groups == 1 and drained.pending_plans == 0) {
                self.report.outgoing_retired_observed_frame = self.report.rendered_frames;
                break;
            }
            try self.step();
        }
        try t.expect(self.report.outgoing_retired_observed_frame != null);
        // Both sets belong to one still-loaded generation. No source close or
        // unbind is expected just because the outgoing group has retired.
        try t.expect(self.provider.counts.opened == 12 and self.provider.counts.closed == 0 and self.provider.counts.live == 12);
        try t.expect(self.report.source_stage.?.compare_end_frame > self.report.source_stage.?.compare_start_frame);
        while (self.report.rendered_frames < target_phase.effective_frame + 72000) try self.step();
        self.report.target_stage.?.compare_end_frame = self.report.rendered_frames;
        try t.expect(self.report.rendered_frames - target_phase.effective_frame <= 72255);
        const current = try self.session.bindingIdentity();
        self.report.same_bank = std.meta.eql(original_bank, self.bank.?) and std.meta.eql(original_bank, current.bank) and initial_binding.binding_serial == current.binding_serial;
        self.report.same_session = original_session == self.session;
        try t.expect(self.report.same_bank and self.report.same_session);
        _ = try self.waitRequest(try self.session.stop(original_bank), .stop, self.report.rendered_frames);
        for (0..32) |_| {
            const drain = try self.session.shutdownStatus();
            if (drain.active_music_groups == 0 and drain.retired_music_groups == 0 and drain.pending_plans == 0) break;
            try self.step();
        }
        self.session.unload(original_bank) catch |err| if (err != error.DrainPending) return err;
        for (0..48) |_| {
            const snapshot = try self.session.snapshot();
            if (snapshot.state == .uninitialized and snapshot.bank == null) {
                self.bank = null;
                return;
            }
            try self.step();
        }
        return error.UnloadNotDrainedWithinBudget;
    }
    fn drainCompletions(self: *Host) !void {
        // Host completion records include Music layers. They are independent of
        // the four request receipts, and do not imply that an SFX was posted.
        while (true) {
            // At the fixed observation cap, fail before popping an unrecordable
            // record. Reaching the cap is conservatively a failed observation.
            if (self.completion_count == self.completions.len) {
                self.report.host_completion_capacity_reached = true;
                return error.FixedCompletionObservationExceeded;
            }
            const completion = (try self.session.pollCompletion()) orelse return;
            self.completions[self.completion_count] = completion;
            self.completion_count += 1;
            self.report.host_completions = self.completions[0..self.completion_count];
            self.report.host_completion_count = self.completion_count;
        }
    }
    fn finish(self: *Host) !void {
        self.report.cleanup_stage = "worker_completion";
        if (self.worker.request.load(.acquire) != self.worker.completed.load(.acquire)) {
            const serial = self.worker.request.load(.acquire);
            _ = self.worker.finishOne(serial) catch |err| blk: {
                // A completed operation error is not unknown thread custody.
                // Keep the original run error, then cancel/drain its real load.
                if (self.worker.completed.load(.acquire) != serial) return err;
                break :blk false;
            };
        }
        self.report.cleanup_stage = "begin_shutdown";
        if (!self.shutdown_started) {
            self.shutdown_started = true;
            self.session.beginShutdown() catch |err| switch (err) {
                error.DrainPending, error.CommandQueueFull => {},
                else => return err,
            };
        }
        var drained = false;
        for (0..64) |_| {
            self.report.cleanup_stage = "load_result";
            if (self.load_ticket) |ticket| {
                const result = try self.session.pollLoad(ticket);
                if (result != .pending) {
                    try self.session.acknowledgeLoad(ticket);
                    self.load_ticket = null;
                }
            }
            self.report.cleanup_stage = "request_receipts";
            while (try self.session.pollReceipt()) |_| {}
            self.report.cleanup_stage = "sfx_absence";
            const status = try self.session.status();
            if (status.sfx_instance != null or status.sfx_credit_held) return error.UnexpectedSfxOwnership;
            self.report.sfx_absence_observed = true;
            self.report.cleanup_stage = "host_completions";
            try self.drainCompletions();
            self.report.cleanup_stage = "device_loss";
            const loss = try self.session.lossStatus();
            if (loss.pending or loss.lost) return error.UnexpectedDeviceLossDuringCleanup;
            self.report.cleanup_stage = "drain_status";
            const drain = try self.session.shutdownStatus();
            const binding = status.binding orelse return error.MissingBindingStatusDuringCleanup;
            if (self.load_ticket == null and drain.control_drained and drain.load_transactions == 0 and drain.active_music_groups == 0 and drain.retired_music_groups == 0 and drain.sample_leases == 0 and drain.provider_sources == 0 and !drain.source_close_pending and binding.current == null) {
                drained = true;
                break;
            }
            self.report.cleanup_stage = "drain_progress";
            try self.step();
        }
        if (!drained) return error.FixedShutdownDrainBudgetExceeded;
        self.report.cleanup_stage = "worker_join";
        try self.worker.join();
        self.worker_custody_clear = true;
        self.report.worker_joined = self.report.worker_started;
        self.report.cleanup_stage = "session_close";
        const closed = try self.session.close();
        self.report.session_closed = true;
        self.report.shutdown_resources_observed = true;
        self.report.host_completion_loss_exhausted = closed.host_completion_loss.exhausted;
        self.report.host_completion_observation_complete = closed.host_completion_loss.dropped_records == 0 and !closed.host_completion_loss.exhausted;
        self.report.shutdown_sample_leases = closed.shutdown.sample_leases;
        self.report.shutdown_live_instances = closed.shutdown.live_instances;
        self.report.host_completion_dropped = closed.host_completion_loss.dropped_records;
        if (closed.shutdown.sample_leases != 0 or closed.shutdown.live_instances != 0 or closed.host_completion_loss.dropped_records != 0 or closed.host_completion_loss.exhausted) return error.CleanupResourcesNotReturned;
        self.report.cleanup_stage = "provider_return";
        self.observeProvider();
        try t.expect(self.provider.binding == null and self.provider.counts.live == 0);
        try t.expect(self.provider.counts.binds == self.provider.counts.unbound and self.provider.counts.opened == self.provider.counts.closed);
        try self.provider.destroy();
        self.report.provider_destroyed = true;
        self.report.cleanup_stage = "closed";
    }
    fn observeProvider(self: *Host) void {
        if (self.report.provider_destroyed) return;
        self.report.provider_binds = self.provider.counts.binds;
        self.report.provider_unbound = self.provider.counts.unbound;
        self.report.provider_opened = self.provider.counts.opened;
        self.report.provider_closed = self.provider.counts.closed;
        self.report.provider_read_attempts = self.provider.counts.read_attempts;
        self.report.provider_live = self.provider.counts.live;
    }
    fn retainFailure(self: *Host) void {
        self.worker.join() catch |err| {
            std.debug.print("stream crossfade retained Worker/backing: {s}\n", .{@errorName(err)});
            return;
        };
        // This reports the actual fallback join, not a fabricated close. The
        // heap is still retained unless session.close itself really succeeded.
        self.worker_custody_clear = true;
        self.report.worker_joined = self.report.worker_started;
    }
};

const sound_names = [_][]const u8{ "explore-harmony", "explore-bass", "explore-motif", "explore-percussion", "combat-harmony", "combat-bass", "combat-motif", "combat-percussion", "tension-harmony", "tension-bass", "tension-motif", "tension-percussion" };
const sound_hashes = [_][]const u8{
    "ede2f4f9a85951f7d8515d3a034b18204425479756712b253c177995d3252272",
    "3c88f75469ef251dba8d3c28440f208fc3724c66a2dfe32e00974c04c08c32af",
    "d3214c12e595629a583a1e42d48997a7c4b6fbc61dc40f71a83125b95d4b0545",
    "a1b477aff2fbf80769df5f4ee5c678e4a1de52724bcce77767715b0c39af91ec",
    "638c779b91c4af4f3f937a1a0ef26f0ec64fb2ec9e1a97ab4c6ebf57bd01a7b8",
    "7164a98b3c707ce0861284ab1b911dcec653a6732932be1948076260acbc857b",
    "70abf722d68b75321be9fea5a83ad2263591b402904148b0cf0ea3c14f8f2b16",
    "0a10675d160adf04fcc94d3ac8b8be90c5c391a53ea0c99599147d46c45f81e2",
    "cba19e54f4fa8dac970c4491b16b7a3217f8fce333081ff09acba1f53db989e0",
    "67308dc315b44c56abf558eb20ed452e319ae19a6ddc3de19035e8cd6f3ec65f",
    "17aeed15e6cfeb2c9dc9f6310a7db5f34ff5050764b1fc285d660ddc95ca81d1",
    "90bcf85cdbd5ce37764d94d162b0addc1c8085f54456aef41376314cd18d7737",
};
fn inspectBank(bytes: []const u8, report: *Report) !rt.virtual_voice.Admission {
    var assets = try audio.assets.loadExplicit(io, a, .{ .compiled_music = bytes });
    defer assets.deinit();
    const loaded = &assets.compiled_music;
    const tables = loaded.tables;
    try t.expect(loaded.metadata.generation == 206);
    try t.expect(tables.platforms.len == 1 and loaded.metadata.profile == 0 and loaded.bus_graph == null);
    try t.expect(tables.contexts.len == 1 and tables.logic.len == 2 and tables.instructions.len == 5 and tables.curves.len == 0);
    try t.expect(tables.themes.len == 1 and tables.buses.len == 1 and tables.buses[0].gain_db == 0 and tables.buses[0].layout == .mono);
    try t.expect(tables.selectors.len == 2 and tables.candidates.len == 3 and tables.parameters.len == 1);
    try t.expect(tables.contexts[0].kind == .boolean and tables.contexts[0].key.id == context_key.value());
    try t.expect(tables.selectors[0].kind == .fixed and tables.selectors[0].candidates.first == 0 and tables.selectors[0].candidates.count == 1);
    try t.expect(tables.selectors[1].kind == .condition and tables.selectors[1].candidates.first == 1 and tables.selectors[1].candidates.count == 2);
    for (tables.candidates, 0..) |candidate, index| try t.expect(candidate.segment == index and candidate.condition == (if (index == 0) std.math.maxInt(u32) else index - 1));
    try t.expect(tables.transitions.len == 2 and tables.transition_paths.len == 2);
    try t.expect(tables.sounds.len == 12 and tables.layers.len == 12 and tables.segments.len == 3 and tables.states.len == 2);
    try t.expect(tables.states[0].key.id == source_state.value() and tables.states[1].key.id == target_state.value());
    try t.expect(tables.fill_steps.len == 0 and tables.fills.len == 1 and tables.fills[0].steps.count == 0 and tables.stinger_policies.len == 0);
    for (tables.transitions, tables.transition_paths, 0..) |transition, path, index| {
        try t.expect(transition.key.id == transition_ids[index] and transition.fill == std.math.maxInt(u32) and transition.fade_ticks == 240 and transition.overlap_frames == fade_frames);
        try t.expect(transition.from == 0 and transition.to == 1 and transition.selector == 1 and transition.condition == index);
        try t.expect(transition.sync == .authored_exit_cue and transition.fallback == .reject and transition.compatibility == 24 and transition.paths.first == index and transition.paths.count == 1);
        try t.expect(path.transition == index and path.source_exit == 1 and path.target_entry == (index + 1) * 2);
        try t.expect(path.fill == std.math.maxInt(u32) and path.handoff == .continuous);
        try t.expect(tables.cues[path.source_exit].frame == 96000 and tables.cues[path.source_exit].tail_frames == fade_frames and tables.cues[path.target_entry].frame == 0);
    }
    for (tables.layers, 0..) |layer, index| try t.expect(layer.required == 1 and layer.source_start == 0 and layer.gain_db == 0 and layer.gain_curve == std.math.maxInt(u32) and layer.bus == 0 and layer.sound == index and layer.segment == index / 4);
    for (tables.sounds, sound_names, sound_hashes) |sound, name, wanted_hash| {
        try t.expect(sound.key.id == try music.hashName(name) and sound.storage == .streaming);
        try t.expect(sound.frames == 384000 and sound.channels == 1 and sound.layout == .mono and sound.channel_mask == 4);
        try t.expect(tables.codecs[sound.codec].kind == .ogg_opus and sound.chunks.count > 0 and sound.seeks.count > 0);
        const imported = tables.import_reports[sound.import_report];
        try t.expect(std.mem.eql(u8, &std.fmt.bytesToHex(imported.source_hash, .lower), wanted_hash));
        try t.expect(imported.source_format == .wav_integer and imported.source_frames == 384000 and imported.source_sample_rate == 48000 and imported.target_sample_rate == 48000 and imported.bypass == 1);
    }
    const segment_names = [_][]const u8{ "explore-loop", "combat-loop", "tension-loop" };
    for (tables.segments, segment_names) |segment, name| {
        try t.expect(segment.key.id == try music.hashName(name));
        try t.expect(segment.storage == .streaming and segment.frames == 384000 and segment.loop_start == 0 and segment.loop_end == 384000);
        try t.expect(segment.layers.count == 4);
    }
    const platform = tables.platforms[0];
    try t.expect(std.meta.eql(platform.profile_hash, rt.virtual_voice.platformHash(platform)));
    try t.expect(platform.key.name == 47 and std.mem.eql(u8, &std.fmt.bytesToHex(platform.profile_hash, .lower), "9c89a784ff28874096e135b79ee166b576802b6b58957cf6e389459f4b627fab"));
    try t.expect(platform.key.id == try music.hashName("lantern-owned-stage-v1"));
    try t.expect(platform.resident_limit_bytes == rt.streaming.release_profile.resident_limit_bytes);
    report.content_sha256 = std.fmt.bytesToHex(loaded.content_hash, .lower);
    report.platform_profile_sha256 = std.fmt.bytesToHex(platform.profile_hash, .lower);
    return rt.virtual_voice.admitWithPlatform(platform, .{ .platform_id = platform.key.id, .platform_hash = platform.profile_hash, .segment_resident_limit_bytes = platform.resident_limit_bytes, .max_real_voices = 8, .max_virtual_voices = 0, .max_groups = 8, .max_stingers = 0, .resident_budget_bytes = 64 * 1024 * 1024, .stream_budget_bytes = 192 * 1024 * 1024 });
}
const Args = struct { bank: []const u8, output: []const u8, context_value: bool };
fn executeWithBudget(init: std.process.Init, args: Args, budget: *Budget) !bool {
    io = init.io;
    a = budget.allocator();
    const output = try createOutputDir(args.output);
    defer output.close(io);
    var report: Report = .{ .context_value = args.context_value };
    var bank: ?[]u8 = null;
    const pcm = try a.alloc(f32, @as(usize, max_frames) * 2);
    var host: ?*Host = null;
    // This defer runs after serialization buffer defers. Unknown live facade
    // custody retains all reachable host/bank/PCM and its heap allocator owner.
    defer if (host == null or (host.?.worker_custody_clear and report.session_closed and report.provider_destroyed)) {
        if (host) |value| a.destroy(value);
        if (bank) |bytes| a.free(bytes);
        a.free(pcm);
    };
    run(args, &bank, &report, pcm, &host) catch |err| {
        report.error_name = @errorName(err);
    };
    if (host) |value| {
        value.finish() catch |err| {
            report.cleanup_error = @errorName(err);
            value.retainFailure();
        };
        if (value.worker_custody_clear) value.observeProvider();
        report.worker_calls = value.worker.calls;
        report.control_ticks = value.ticks;
        report.render_quanta = value.quanta;
    }
    const rendered = pcm[0..@as(usize, @intCast(report.rendered_frames * 2))];
    report.metrics = analyze(rendered);
    if (!report.metrics.finite or report.metrics.clipped_samples != 0 or report.metrics.rms < 0.00001) if (report.error_name == null) {
        report.error_name = "PcmQualityFailed";
    };
    const passed = report.error_name == null and report.cleanup_error == null and report.same_bank and report.same_session and
        report.request_accepted == 4 and report.request_terminal == 4 and report.context_applied and report.peak_music_instances == 8 and report.peak_stream_windows == 8 and report.source_stage != null and report.target_stage != null and
        report.worker_started and report.worker_joined and report.session_closed and report.provider_destroyed and report.outgoing_retired_observed_frame != null and report.shutdown_resources_observed and report.host_completion_observation_complete and report.shutdown_sample_leases == 0 and report.shutdown_live_instances == 0 and report.host_completion_dropped == 0;
    report.result = if (passed) "passed" else "failed";
    report.requested_allocator_peak_before_artifact_bytes = budget.peak.load(.acquire);
    var artifacts: [2]Artifact = undefined;
    var artifact_count: usize = 0;
    var written: usize = 0;
    if (report.metrics.finite) {
        const buffer = try a.alloc(u8, @as(usize, max_frames) * 4 + 128);
        defer a.free(buffer);
        var writer = std.Io.Writer.fixed(buffer);
        try audio.device.writeWavHeader(&writer, @intCast(report.rendered_frames), 48000, audio.device.channel_layout.stereo);
        try audio.device.writeWavSamples(&writer, rendered);
        artifacts[artifact_count] = try writeFresh(output, "output.wav", writer.buffered(), &written);
        report.output_sha256 = artifacts[artifact_count].sha256;
        artifact_count += 1;
    }
    const report_bytes = try boundedJson(report, max_report_bytes);
    defer a.free(report_bytes);
    artifacts[artifact_count] = try writeFresh(output, "report.json", report_bytes, &written);
    artifact_count += 1;
    const manifest = try boundedJson(.{ .schema = "bugu.sme.owned-stream-selector-crossfade-artifacts/v1", .result = report.result, .files = artifacts[0..artifact_count], .listed_bytes = written, .output_budget_bytes = max_output_bytes, .self_hash_excluded = true }, 65536);
    defer a.free(manifest);
    _ = try writeFresh(output, "artifacts.json", manifest, &written);
    return passed;
}
fn run(args: Args, bank: *?[]u8, report: *Report, pcm: []f32, host_out: *?*Host) !void {
    bank.* = try readInput(args.bank, max_bank_bytes);
    report.bank_sha256 = digest(bank.*.?);
    const admission = try inspectBank(bank.*.?, report);
    const host = try Host.create(bank.*.?, admission, report, pcm);
    // Publish the owning heap pointer before starting a real Worker, so every
    // subsequent failure can confirm join or conservatively retain its backing.
    host_out.* = host;
    try host.worker.start();
    report.worker_started = true;
    try host.load(bank.*.?);
    try host.play();
}
pub fn main(init: std.process.Init) void {
    var args = std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa) catch std.process.exit(2);
    defer args.deinit();
    _ = args.skip();
    var next_arg = args.next();
    if (next_arg) |first| if (std.mem.eql(u8, first, "--check-allocator-leak-exit")) {
        if (args.next() != null) std.process.exit(2);
        checkAllocatorLeakExit() catch |err| {
            std.debug.print("allocator leak exit check: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
        std.process.exit(3);
    };
    var bank: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    var selected: ?bool = null;
    var invalid = false;
    while (next_arg) |arg| : (next_arg = args.next()) {
        if (std.mem.eql(u8, arg, "--bank") and bank == null) bank = args.next() orelse {
            invalid = true;
            break;
        } else if (std.mem.eql(u8, arg, "--output-dir") and output == null) output = args.next() orelse {
            invalid = true;
            break;
        } else if (std.mem.eql(u8, arg, "--context") and selected == null) {
            const value = args.next() orelse {
                invalid = true;
                break;
            };
            if (std.mem.eql(u8, value, "true")) selected = true else if (std.mem.eql(u8, value, "false")) selected = false else {
                invalid = true;
                break;
            }
        } else {
            invalid = true;
            break;
        }
    }
    if (invalid or bank == null or output == null or selected == null) {
        std.debug.print("Usage: sme-owned-stream-selector-crossfade-demo --bank <compiled> --output-dir <fresh-directory> --context false|true\n", .{});
        std.process.exit(2);
    }
    const passed = execute(init, .{ .bank = bank.?, .output = output.?, .context_value = selected.? }) catch |err| {
        std.debug.print("stream crossfade demo failed: {s}; preserve partial artifacts\n", .{@errorName(err)});
        std.process.exit(1);
    };
    if (!passed) {
        std.debug.print("stream crossfade demo failed; inspect report and partial WAV\n", .{});
        std.process.exit(1);
    }
    std.Io.File.stdout().writeStreamingAll(init.io, "sme-owned-stream-selector-crossfade-demo: PASS (bounded execution; independent oracle required)\n") catch std.process.exit(1);
}

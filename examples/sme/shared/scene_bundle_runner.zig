//! One bounded scene execution owner shared by fixture and project consumers.
//! Serial offline entry only; real receipts, retirement and cleanup are mandatory.
//! Content inspection is not authority: the real session re-admits the bank.
const std = @import("std");
const builtin = @import("builtin");
const audio = @import("bugu_audio");
const music = audio.music;
const rt = audio.runtime;
const Session = music.OwnedStreamStageSessionV1;
const script_host = @import("sme-scene-script-host");
const bundle = @import("sme-scene-bundle");
const quantum: u32 = 256;
const max_frames: u32 = 1048576;
const max_render_quanta: usize = max_frames / quantum;
const max_worker_calls: usize = 32768;
const max_control_ticks: usize = 16384;
const max_bank_bytes: usize = 16 * 1024 * 1024;
const max_report_bytes: usize = 1024 * 1024;
const max_output_bytes: usize = 8 * 1024 * 1024;
const configuration: music.MusicRuntimeConfigV1 = .{ .kind = .offline, .control_driver = .integrated, .quantum_frames = quantum, .streaming_reservation = .release_profile };
var io: std.Io = undefined;
var a: std.mem.Allocator = undefined;
var executing = std.atomic.Value(bool).init(false);
const max_script_bytes: usize = 16 * 1024;
const fade_frames: u32 = 6000;
const Metrics = struct { sample_count: usize = 0, finite: bool = true, peak: f64 = 0, rms: f64 = 0, clipped_samples: usize = 0, nonzero_samples: usize = 0 };
const Artifact = struct { name: []const u8, bytes: usize, sha256: [64]u8 };
const StageFact = struct { entry_frame: u64, compare_start_frame: u64, compare_end_frame: u64 = 0, segment_id: u64, asset_generation: u64, transport_epoch: u64 };
const RequestFact = struct {
    action_id: u32,
    request_id: u64,
    operation: enum { start, state, stop },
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
    settled_frame: ?u64 = null,
};
const TransitionFact = struct {
    request_id: u64,
    from_state: u64,
    to_state: u64,
    source_segment: u64,
    target_segment: u64,
    onset_frame: u64,
    settled_frame: u64,
    overlap_frames: u32 = fade_frames,
    retired_groups_at_onset: u32,
    settled_window_count: u32,
};
pub const Report = struct {
    schema: []const u8 = "bugu.sme.owned-scene-cycle-report/v1",
    result: []const u8 = "failed",
    error_name: ?[]const u8 = null,
    cleanup_error: ?[]const u8 = null,
    overlap_frames: u32 = fade_frames,
    peak_music_instances: u32 = 0,
    peak_stream_windows: u32 = 0,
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
    script_sha256: [64]u8 = @splat('0'),
    bundle_manifest_sha256: ?[64]u8 = null,
    bundle_validation: ?bundle.Diagnostic = null,
    content_metadata_observed: bool = false,
    resolved_state_ids: [4]u64 = @splat(0),
    resolved_transition_ids: [4]u64 = @splat(0),
    resolved_segment_ids: [4]u64 = @splat(0),
    resolved_sources: ?[]const bundle.Source = null,
    script_actions_completed: usize = 0,
    stages: []const StageFact = &.{},
    transitions: []const TransitionFact = &.{},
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
    max_worker_calls: usize = max_worker_calls,
    max_control_ticks: usize = max_control_ticks,
    output_budget_bytes: usize = max_output_bytes,
    wall_budget_seconds: u32 = 180,
    metrics: Metrics = .{},
    warnings: struct { silent_or_low_rms: bool = false, clipped_samples: bool = false, peak_instances_below_eight: bool = false, peak_windows_below_eight: bool = false } = .{},
    oracle_scope: []const u8 = "independent original-bank PCM required; all eight 6000-frame overlaps plus stable windows and fresh-entry revisits; not full replay or realtime qualification",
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
fn createOutputDir(path: []const u8, input_bundle: ?std.Io.Dir) !std.Io.Dir {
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
            if (input_bundle) |source| try requireOutsideBundle(parent, source);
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
            return readInputAt(parent, current.name, limit);
        }
    }
}
/// The author reader uses the same POSIX nofollow/nonblocking leaf contract.
/// A FIFO or device is rejected by handle stat without waiting for a writer.
fn openInputLeaf(dir: std.Io.Dir, name: []const u8) !std.Io.File {
    if (builtin.os.tag == .windows) {
        return error.UnsupportedOperation;
    } else if (@hasField(std.posix.O, "NONBLOCK") and @hasField(std.posix.O, "NOFOLLOW")) {
        var flags: std.posix.O = .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOFOLLOW = true };
        if (@hasField(std.posix.O, "CLOEXEC")) flags.CLOEXEC = true;
        if (@hasField(std.posix.O, "NOCTTY")) flags.NOCTTY = true;
        const fd = try std.posix.openat(dir.handle, name, flags, 0);
        return .{ .handle = fd, .flags = .{ .nonblocking = true } };
    } else return error.UnsupportedOperation;
}
fn readInputAt(dir: std.Io.Dir, name: []const u8, limit: usize) ![]u8 {
    const file = try openInputLeaf(dir, name);
    defer file.close(io);
    const before = try file.stat(io);
    if (before.kind != .file or before.size > limit) return error.InvalidInputFile;
    var reader = file.reader(io, &.{});
    const bytes = try reader.interface.allocRemaining(a, .limited(try std.math.add(usize, limit, 1)));
    errdefer a.free(bytes);
    const after = try file.stat(io);
    if (bytes.len > limit or after.kind != .file or after.size != before.size or after.inode != before.inode or !std.meta.eql(after.mtime, before.mtime) or !std.meta.eql(after.ctime, before.ctime) or bytes.len != before.size) return error.InputChangedDuringRead;
    return bytes;
}
fn openInputBundle(path: []const u8) !std.Io.Dir {
    if (path.len == 0 or path.len > 4096) return error.InvalidInputPath;
    var components = std.fs.path.componentIterator(path);
    var current = try std.Io.Dir.cwd().openDir(io, components.root() orelse ".", .{ .follow_symlinks = false, .iterate = true });
    errdefer current.close(io);
    var count: usize = 0;
    while (components.next()) |part| {
        if (std.mem.eql(u8, part.name, ".") or std.mem.eql(u8, part.name, "..")) return error.InvalidInputPath;
        const next = try current.openDir(io, part.name, .{ .follow_symlinks = false, .iterate = true });
        current.close(io);
        current = next;
        count += 1;
    }
    if (count == 0) return error.InvalidInputPath;
    return current;
}
fn validateBundleInventory(dir: std.Io.Dir) !void {
    var seen: u3 = 0;
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        const index: u2 = if (std.mem.eql(u8, entry.name, bundle.bank_filename)) 0 else if (std.mem.eql(u8, entry.name, bundle.script_filename)) 1 else if (std.mem.eql(u8, entry.name, bundle.manifest_filename)) 2 else return error.UnexpectedBundleEntry;
        const bit = @as(u3, 1) << index;
        if (seen & bit != 0) return error.UnexpectedBundleEntry;
        seen |= bit;
        const file = try openInputLeaf(dir, entry.name);
        defer file.close(io);
        if ((try file.stat(io)).kind != .file) return error.InvalidInputFile;
    }
    if (seen != 7) return error.IncompleteBundle;
}
fn requireOutsideBundle(parent: std.Io.Dir, source: std.Io.Dir) !void {
    var source_buffer: [4096]u8 = undefined;
    var parent_buffer: [4096]u8 = undefined;
    const source_path = source_buffer[0..try source.realPath(io, &source_buffer)];
    const parent_path = parent_buffer[0..try parent.realPath(io, &parent_buffer)];
    if (std.mem.eql(u8, parent_path, source_path) or
        (parent_path.len > source_path.len and std.mem.startsWith(u8, parent_path, source_path) and parent_path[source_path.len] == '/')) return error.OutputInsideBundle;
    // Compare every held parent ancestor too, covering directory aliases such
    // as bind mounts rather than relying solely on a lexical path prefix.
    var current = try parent.openDir(io, ".", .{ .follow_symlinks = false });
    defer current.close(io);
    const source_stat = try source.stat(io);
    for (0..256) |_| {
        if ((try current.stat(io)).inode == source_stat.inode) return error.OutputInsideBundle;
        var buffer: [4096]u8 = undefined;
        const path = buffer[0..try current.realPath(io, &buffer)];
        if (std.mem.eql(u8, path, "/")) return;
        const next = try current.openDir(io, "..", .{ .follow_symlinks = false });
        current.close(io);
        current = next;
    }
    return error.OutputParentDepthExceeded;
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
/// One serial owner only. Unknown Worker/allocator custody poisons this module
/// for the rest of the process: never overwrite io/a while retained users exist.
pub fn execute(init: std.process.Init, args: Args, policy: Policy) !Outcome {
    if (executing.swap(true, .acq_rel)) return error.SceneRunnerAlreadyActive;
    const owner = createBudgetOwner() catch |err| {
        executing.store(false, .release);
        return err;
    };
    const outcome = executeWithBudget(init, args, policy, owner.budget) catch |err| {
        if (owner.budget.used.load(.acquire) == budget_external_bytes) {
            try releaseKnownBudget(owner);
            executing.store(false, .release);
        }
        return err;
    };
    if (!outcome.passed) {
        if (owner.budget.used.load(.acquire) == budget_external_bytes) {
            try releaseKnownBudget(owner);
            executing.store(false, .release);
        }
        return outcome;
    }
    try releaseKnownBudget(owner);
    executing.store(false, .release);
    return outcome;
}

pub fn checkAllocatorLeakExit() !void {
    const owner = try createBudgetOwner();
    _ = try owner.shell.allocator().create(Budget);
    try releaseKnownBudget(owner);
    return error.ExpectedAllocatorLeakNotDetected;
}

const Host = struct {
    session: *Session,
    resolved: bundle.Resolved,
    legacy_fixture_quality: bool,
    worker: Worker,
    provider: *music.BankSourceProviderV2,
    report: *Report,
    pcm: []f32,
    bank: ?music.MusicBankRefV1 = null,
    load_ticket: ?music.MusicLoadTicketV1 = null,
    worker_custody_clear: bool = false,
    requests: [10]RequestFact = undefined,
    stages: [9]StageFact = undefined,
    stage_count: usize = 0,
    transitions: [8]TransitionFact = undefined,
    transition_count: usize = 0,
    request_count: usize = 0,
    started: @TypeOf(std.Io.Clock.awake.now(io)),
    ticks: usize = 0,
    quanta: usize = 0,
    output: [quantum * 2]f32 = undefined,
    shutdown_started: bool = false,
    completions: [128]rt.Completion = undefined,
    completion_count: usize = 0,
    settled_window_count: u32 = 0,
    fn create(bytes: []const u8, resolved: bundle.Resolved, legacy_fixture_quality: bool, report: *Report, pcm: []f32) !*Host {
        const self = try a.create(Host);
        errdefer a.destroy(self);
        // This facade requires a startup-owned event sample. It is never posted
        // here and is not source music or an imitation of a Lantern recording.
        const provider = try music.BankSourceProviderV2.create(a, bytes, .{});
        errdefer provider.destroy() catch unreachable;
        try t.expect(provider.stream_count == 16);
        const session = if (resolved.variable_tracks) try Session.createSceneStreamCrossfadeV2(a, configuration, resolved.admission, .{ .event_id = 17, .mono_48k_samples = &.{0} }, resolved.transition_ids) else try Session.createSceneStreamCrossfadeV1(a, configuration, resolved.admission, .{ .event_id = 17, .mono_48k_samples = &.{0} }, resolved.transition_ids);
        self.* = .{ .session = session, .resolved = resolved, .legacy_fixture_quality = legacy_fixture_quality, .worker = .{ .session = session }, .provider = provider, .report = report, .pcm = pcm, .started = std.Io.Clock.awake.now(io) };
        return self;
    }
    fn tick(self: *Host) !void {
        if (self.started.durationTo(std.Io.Clock.awake.now(io)).nanoseconds >= 180 * std.time.ns_per_s) return error.FixedCaseWallBudgetExceeded;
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
                try t.expect(self.provider.counts.binds == 1 and self.provider.counts.opened == 16 and self.provider.counts.live == 16);
                return;
            }
            try t.expect(loaded == .pending);
            try self.tick();
        }
        return error.LoadNotReadyWithinBudget;
    }
    fn waitRequest(self: *Host, ticket: music.MusicRequestTicketV1, operation: @FieldType(RequestFact, "operation"), submitted: u64, runner: *script_host.Runner, deadline_frame: u64, action_id: u32) !?music.PhaseReceipt {
        if (self.request_count == self.requests.len) return error.RequestFactBudgetExceeded;
        const index = self.request_count;
        self.requests[index] = .{ .action_id = action_id, .request_id = ticket.request_id, .operation = operation, .submitted_frame = submitted, .bank_context = ticket.bank.context, .asset_generation = ticket.bank.asset_generation };
        self.request_count += 1;
        self.report.requests = self.requests[0..self.request_count];
        for (0..max_render_quanta) |_| {
            if (self.report.rendered_frames > deadline_frame) return error.ScriptActionDeadlineExceeded;
            while (try self.session.pollReceipt()) |receipt| {
                try runner.observe(receipt, self.report.rendered_frames);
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
    fn waitSettled(self: *Host, runner: *script_host.Runner, deadline_frame: u64) !u64 {
        for (0..max_render_quanta) |_| {
            if (self.report.rendered_frames > deadline_frame) return error.ScriptActionDeadlineExceeded;
            const progress = try self.session.sceneProgress(self.bank.?);
            if (progress.settled) {
                // This is the facade's actual group/window retirement proof,
                // not a delay or the target onset receipt relabelled complete.
                var expected_windows: u32 = 0;
                const segment_id = self.resolved.segment_ids[(self.stage_count - 1) % 4];
                for (self.resolved.sources[0..self.resolved.source_count]) |source| if (source.segment_id == segment_id) { expected_windows += 1; };
                try t.expect(progress.window_count == expected_windows and progress.source_incarnation != 0);
                self.settled_window_count = progress.window_count;
                try t.expect(if (self.resolved.variable_tracks) try runner.settledV2(progress, expected_windows) else try runner.settled(progress));
                try self.drainCompletions();
                return progress.render_frame;
            }
            try self.step();
        }
        return error.SceneNotSettledWithinBudget;
    }
    fn play(self: *Host, program: script_host.Program) !void {
        const original_session = self.session;
        const original_bank = self.bank.?;
        const initial_binding = try self.session.bindingIdentity();
        var runner = try script_host.Runner.init(program, original_bank);
        while (!runner.isComplete()) {
            const action = (try runner.next(self.report.rendered_frames)) orelse {
                try self.step();
                continue;
            };
            const submitted = self.report.rendered_frames;
            const ticket = switch (action.operation) {
                .start => try self.session.start(original_bank, action.state.?),
                .state => try self.session.requestSceneState(original_bank, action.state.?),
                .stop => try self.session.stop(original_bank),
            };
            try runner.submitted(ticket, submitted);
            const operation: @FieldType(RequestFact, "operation") = switch (action.operation) {
                .start => .start,
                .state => .state,
                .stop => .stop,
            };
            const phase = (try self.waitRequest(ticket, operation, submitted, &runner, action.deadline_frame, action.action_id)).?;
            if (action.operation == .stop) {
                try t.expect(self.stage_count == 9 and self.transition_count == 8);
                self.stages[self.stage_count - 1].compare_end_frame = submitted;
                // The old fixture oracle requests a long final stable window;
                // generic scripts need actual settled/drain proof, not this dwell.
                if (self.legacy_fixture_quality) try t.expect(submitted >= self.stages[self.stage_count - 1].entry_frame + 32768);
                var drained = false;
                for (0..64) |_| {
                    if (self.report.rendered_frames > action.deadline_frame) return error.ScriptActionDeadlineExceeded;
                    const drain = try self.session.shutdownStatus();
                    if (drain.active_music_groups == 0 and drain.retired_music_groups == 0 and drain.pending_plans == 0 and drain.prepared_stream_windows == 0) {
                        try t.expect(try runner.drained(self.report.rendered_frames, true));
                        self.requests[self.request_count - 1].settled_frame = self.report.rendered_frames;
                        drained = true;
                        break;
                    }
                    try self.step();
                }
                try t.expect(drained);
            } else {
                if (self.stage_count == self.stages.len) return error.SceneStageBudgetExceeded;
                const index = self.stage_count;
                self.stages[index] = try self.stage(phase);
                self.stage_count += 1;
                self.report.stages = self.stages[0..self.stage_count];
                const snapshot = try self.session.snapshot();
                try t.expect(snapshot.committed_state == action.state.?);
                try t.expect(snapshot.committed_segment.value() == self.resolved.segment_ids[index % 4]);
                if (action.operation == .state) {
                    try t.expect(index > 0 and self.transition_count < self.transitions.len);
                    const previous = &self.stages[index - 1];
                    // Only the fixture schedule promises its first authored cue.
                    // Generic scripts record the actual admitted onset, including later loops.
                    if (self.legacy_fixture_quality) try t.expect(phase.effective_frame == previous.entry_frame + self.resolved.exit_frames[(index - 1) % 4]);
                    previous.compare_end_frame = phase.effective_frame;
                    self.stages[index].compare_start_frame = phase.effective_frame + fade_frames;
                    const onset = try self.session.shutdownStatus();
                    try t.expect(onset.retired_music_groups > 0);
                    const settled_frame = try self.waitSettled(&runner, action.deadline_frame);
                    self.requests[self.request_count - 1].settled_frame = settled_frame;
                    try t.expect(settled_frame >= phase.effective_frame + fade_frames);
                    self.transitions[self.transition_count] = .{
                        .request_id = ticket.request_id,
                        .from_state = self.resolved.state_ids[(index - 1) % 4].value(),
                        .to_state = action.state.?.value(),
                        .source_segment = previous.segment_id,
                        .target_segment = self.stages[index].segment_id,
                        .onset_frame = phase.effective_frame,
                        .settled_frame = settled_frame,
                        .retired_groups_at_onset = onset.retired_music_groups,
                        .settled_window_count = self.settled_window_count,
                    };
                    self.transition_count += 1;
                    self.report.transitions = self.transitions[0..self.transition_count];
                } else {
                    try t.expect(index == 0);
                    self.requests[self.request_count - 1].settled_frame = try self.waitSettled(&runner, action.deadline_frame);
                }
                // No source provider binding or handle is reopened on revisit.
                // Fresh real stream windows are owned by runtime group/request.
                try t.expect(self.provider.counts.opened == 16 and self.provider.counts.closed == 0 and self.provider.counts.live == 16);
            }
            self.report.script_actions_completed += 1;
        }
        try t.expect(self.request_count == 10 and self.report.script_actions_completed == 10);
        const current = try self.session.bindingIdentity();
        self.report.same_bank = std.meta.eql(original_bank, self.bank.?) and std.meta.eql(original_bank, current.bank) and initial_binding.binding_serial == current.binding_serial;
        self.report.same_session = original_session == self.session;
        try t.expect(self.report.same_bank and self.report.same_session);
        try self.drainCompletions();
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
        // the script request receipts, and do not imply that an SFX was posted.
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
            std.debug.print("scene cycle retained Worker/backing: {s}\n", .{@errorName(err)});
            return;
        };
        // This reports the actual fallback join, not a fabricated close. The
        // heap is still retained unless session.close itself really succeeded.
        self.worker_custody_clear = true;
        self.report.worker_joined = self.report.worker_started;
    }
};

pub const Args = struct { bank: []const u8 = "", output: []const u8, script: []const u8 = "", manifest: ?[]const u8 = null, bundle_dir: ?[]const u8 = null };
pub const Outcome = struct { passed: bool, error_name: ?[]const u8, cleanup_error: ?[]const u8, custody_closed: bool };
pub const ResolveFn = *const fn (std.mem.Allocator, std.Io, []const u8, []const u8, ?[]const u8, *bundle.Diagnostic) anyerror!bundle.Resolved;
/// Only fixture content/quality policy varies. No policy can disable finite PCM,
/// resource limits, actual executed/settled/drained observations or cleanup.
pub const Policy = struct { resolve: ResolveFn, legacy_fixture_quality: bool = false };

fn executeWithBudget(init: std.process.Init, args: Args, policy: Policy, budget: *Budget) !Outcome {
    io = init.io;
    a = budget.allocator();
    const input_bundle = if (args.bundle_dir) |path| try openInputBundle(path) else null;
    defer if (input_bundle) |dir| dir.close(io);
    if (input_bundle) |dir| {
        if (args.bank.len != 0 or args.script.len != 0 or args.manifest != null) return error.MixedBundleAndLooseInputs;
        try validateBundleInventory(dir);
    }
    const output = try createOutputDir(args.output, input_bundle);
    defer output.close(io);
    var report: Report = .{};
    defer if (report.resolved_sources) |sources| a.free(sources);
    if (!policy.legacy_fixture_quality) {
        report.schema = "bugu.sme.scene-project-report/v1";
        report.oracle_scope = "bounded authored scene execution; raw metrics are not an independent PCM oracle or realtime qualification";
    }
    const manifest_bytes = if (input_bundle) |dir| try readInputAt(dir, bundle.manifest_filename, bundle.max_manifest_bytes) else if (args.manifest) |path| try readInput(path, bundle.max_manifest_bytes) else null;
    defer if (manifest_bytes) |bytes| a.free(bytes);
    if (manifest_bytes) |bytes| report.bundle_manifest_sha256 = digest(bytes);
    const script_bytes = if (input_bundle) |dir| try readInputAt(dir, bundle.script_filename, max_script_bytes) else try readInput(args.script, max_script_bytes);
    defer a.free(script_bytes);
    report.script_sha256 = digest(script_bytes);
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
    run(args, input_bundle, policy, manifest_bytes, script_bytes, &bank, &report, pcm, &host) catch |err| {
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
    report.warnings = .{ .silent_or_low_rms = report.metrics.rms < 0.00001, .clipped_samples = report.metrics.clipped_samples != 0, .peak_instances_below_eight = report.peak_music_instances < 8, .peak_windows_below_eight = report.peak_stream_windows < 8 };
    if (!report.metrics.finite or (policy.legacy_fixture_quality and (report.metrics.clipped_samples != 0 or report.metrics.rms < 0.00001))) if (report.error_name == null) {
        report.error_name = "PcmQualityFailed";
    };
    const passed = report.error_name == null and report.cleanup_error == null and report.same_bank and report.same_session and
        report.request_accepted == 10 and report.request_terminal == 10 and report.script_actions_completed == 10 and report.stages.len == 9 and report.transitions.len == 8 and report.peak_music_instances <= 8 and report.peak_stream_windows <= 8 and
        (!policy.legacy_fixture_quality or (report.peak_music_instances == 8 and report.peak_stream_windows == 8)) and
        report.worker_started and report.worker_joined and report.session_closed and report.provider_destroyed and report.shutdown_resources_observed and report.host_completion_observation_complete and report.shutdown_sample_leases == 0 and report.shutdown_live_instances == 0 and report.host_completion_dropped == 0;
    report.result = if (passed) "passed" else "failed";
    report.requested_allocator_peak_before_artifact_bytes = budget.peak.load(.acquire);
    var artifacts: [4]Artifact = undefined;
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
    artifacts[artifact_count] = try writeFresh(output, "script.json", script_bytes, &written);
    artifact_count += 1;
    if (manifest_bytes) |bytes| {
        artifacts[artifact_count] = try writeFresh(output, "bundle-manifest.json", bytes, &written);
        artifact_count += 1;
    }
    const report_bytes = try boundedJson(report, max_report_bytes);
    defer a.free(report_bytes);
    artifacts[artifact_count] = try writeFresh(output, "report.json", report_bytes, &written);
    artifact_count += 1;
    const manifest = try boundedJson(.{ .schema = if (policy.legacy_fixture_quality) "bugu.sme.owned-scene-cycle-artifacts/v1" else "bugu.sme.scene-project-artifacts/v1", .result = report.result, .files = artifacts[0..artifact_count], .listed_bytes = written, .output_budget_bytes = max_output_bytes, .self_hash_excluded = true }, 65536);
    defer a.free(manifest);
    _ = try writeFresh(output, "artifacts.json", manifest, &written);
    return .{ .passed = passed, .error_name = report.error_name, .cleanup_error = report.cleanup_error, .custody_closed = report.worker_joined and report.session_closed and report.provider_destroyed };
}
fn run(args: Args, input_bundle: ?std.Io.Dir, policy: Policy, manifest_bytes: ?[]const u8, script_bytes: []const u8, bank: *?[]u8, report: *Report, pcm: []f32, host_out: *?*Host) !void {
    bank.* = if (input_bundle) |dir| try readInputAt(dir, bundle.bank_filename, max_bank_bytes) else try readInput(args.bank, max_bank_bytes);
    if (input_bundle) |dir| try validateBundleInventory(dir);
    report.bank_sha256 = digest(bank.*.?);
    var diagnostic: bundle.Diagnostic = .{};
    const resolved = policy.resolve(a, io, bank.*.?, script_bytes, manifest_bytes, &diagnostic) catch |err| {
        report.bundle_validation = diagnostic;
        std.debug.print("scene bundle validation at {s}: {s} ({s})\n", .{ diagnostic.path(), diagnostic.code, @errorName(err) });
        return err;
    };
    report.content_metadata_observed = true;
    for (resolved.state_ids, 0..) |state, index| report.resolved_state_ids[index] = state.value();
    report.resolved_transition_ids = resolved.transition_ids;
    report.resolved_segment_ids = resolved.segment_ids;
    report.resolved_sources = try a.dupe(bundle.Source, resolved.sources[0..resolved.source_count]);
    report.content_sha256 = resolved.content_sha256;
    report.platform_profile_sha256 = resolved.platform_profile_sha256;
    const program = try script_host.Program.parse(a, script_bytes, resolved.catalog);
    // The delivered artifact proves two full visits, not an arbitrary shorter
    // script accepted by the reusable host's separately bounded contract.
    try t.expect(program.count == 10);
    const host = try Host.create(bank.*.?, resolved, policy.legacy_fixture_quality, report, pcm);
    // Publish the owning heap pointer before starting a real Worker, so every
    // subsequent failure can confirm join or conservatively retain its backing.
    host_out.* = host;
    try host.worker.start();
    report.worker_started = true;
    try host.load(bank.*.?);
    try host.play(program);
}

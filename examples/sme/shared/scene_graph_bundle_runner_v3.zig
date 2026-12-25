//! Explicit V3 graph execution owner. No fixture fallback or legacy profile flag.
//! Serial offline entry only; real receipts, retirement and cleanup are mandatory.
//! Content inspection is not authority: the real session re-admits the bank.
const std = @import("std");
const builtin = @import("builtin");
const audio = @import("bugu_audio");
const music = audio.music;
const rt = audio.runtime;
const Session = music.OwnedStreamStageSessionV1;
const wire = @import("sme-scene-graph-artifact-v3");
const bundle = @import("sme-scene-graph-bundle-v3");
const tempo_overlay_bundle = @import("sme-scene-constant-tempo-stinger-bundle-v1");
const overlay_bundle = @import("sme-scene-stinger-bundle-v1");
const tempo_sidechain_bundle = @import("sme-scene-constant-tempo-stinger-sidechain-bundle-v1");
const sidechain_bundle = @import("sme-scene-sidechain-bundle-v1");
const authored_bundle = @import("sme-authored-scene-bundle-v1");
pub const windows_writer = @import("sme-author-windows-private-writer");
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
const StageFact = struct { state_id: u64, track_count: usize, entry_frame: u64, compare_start_frame: u64, compare_end_frame: u64 = 0, segment_id: u64, asset_generation: u64, transport_epoch: u64 };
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
    phase_context: ?u64 = null,
    phase_transport_epoch: ?u64 = null,
    phase_plan_id: ?u64 = null,
    phase_plan_epoch: ?u64 = null,
    phase_id: ?u64 = null,
    phase_asset_generation: ?u64 = null,
    settled_frame: ?u64 = null,
};
const TransitionFact = struct {
    edge_id: u64,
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
const OverlayFact = struct {
    envelope_sha256: [64]u8 = @splat('0'),
    definition_sha256: [64]u8 = @splat('0'),
    audio_sha256: [64]u8 = @splat('0'),
    event_id: u64 = 0,
    sync: []const u8 = "",
    requested_frame: u64 = 0,
    submitted_frame: ?u64 = null,
    ticket_serial: ?u64 = null,
    binding_serial: ?u64 = null,
    asset_generation: ?u64 = null,
    transport_epoch: ?u64 = null,
    device_epoch: ?u64 = null,
    accepted_frame: ?u64 = null,
    accepted_control_tick: ?u64 = null,
    accepted_input_order: ?u64 = null,
    phase_context: ?u64 = null,
    phase_transport_epoch: ?u64 = null,
    phase_asset_generation: ?u64 = null,
    effective_frame: ?u64 = null,
    phase_plan_id: ?u64 = null,
    phase_id: ?u64 = null,
    phase_plan_epoch: ?u64 = null,
    terminal_reason: ?[]const u8 = null,
    boundary_frame: ?u64 = null,
    last_sample_frame: ?u64 = null,
    preparation_failure: ?[]const u8 = null,
    drained_observed_frame: ?u64 = null,
    acknowledged: bool = false,
    real_voice_budget: u16 = 9,
    group_budget: u16 = 3,
    stinger_budget: u16 = 1,
};
const SidechainPhaseFact = struct {
    effective_frame: u64,
    outcome: []const u8,
    phase_context: u64,
    phase_transport_epoch: u64,
    phase_asset_generation: u64,
    phase_plan_id: u64,
    phase_plan_epoch: u64,
    phase_id: u64,
    fn from(value: music.PhaseReceipt) SidechainPhaseFact {
        return .{ .effective_frame = value.effective_frame, .outcome = @tagName(value.outcome), .phase_context = value.token.context.value(), .phase_transport_epoch = value.token.transport_epoch.value(), .phase_asset_generation = value.token.asset_generation.value(), .phase_plan_id = value.token.plan_id.value(), .phase_plan_epoch = value.token.plan_epoch.value(), .phase_id = value.token.phase_id.value() };
    }
};
const SidechainStateFact = struct {
    installed: bool,
    install_phase: ?SidechainPhaseFact,
    retire_phase: ?SidechainPhaseFact,
    retirement_frame: ?u64,
    retirement_kind: ?[]const u8,
    failure: ?[]const u8,
    reserved_bytes: usize,
    graphs: usize,
    routes: usize,
    batches: usize,
    graph_dsp_charged_bytes: usize,
    graph_allocation_bytes: usize,
    bus_metadata_bytes: usize,
    fn from(value: Session.FixedSidechainStatus) SidechainStateFact {
        return .{ .installed = value.installed, .install_phase = if (value.install_phase) |p| SidechainPhaseFact.from(p) else null, .retire_phase = if (value.retire_phase) |p| SidechainPhaseFact.from(p) else null, .retirement_frame = if (value.retirement) |r| r.frame else null, .retirement_kind = if (value.retirement) |r| @tagName(r.kind) else null, .failure = if (value.failure) |f| @tagName(f) else null, .reserved_bytes = value.reserved_bytes, .graphs = value.graphs, .routes = value.routes, .batches = value.batches, .graph_dsp_charged_bytes = value.graph_dsp_charged_bytes, .graph_allocation_bytes = value.graph_allocation_bytes, .bus_metadata_bytes = value.bus_metadata_bytes };
    }
};
const SidechainFact = struct {
    definition_sha256: [64]u8,
    dsp_contract_version: u32 = sidechain_bundle.dsp_contract_version,
    dsp_contract_sha256: [64]u8,
    music_gain_db: i8,
    sidechain_enabled: bool,
    installed: ?SidechainStateFact = null,
    retired: ?SidechainStateFact = null,
    pending_plans_at_close: ?u32 = null,
    overlay_slot_at_close: ?bool = null,
    pcm_qualified: bool = false,
};
const SidechainRun = struct { config: Session.FixedSidechainConfig, fact: *SidechainFact };
const OverlayRun = struct { verified: overlay_bundle.Verified, pcm: []const f32, fact: *OverlayFact, constant_bpm: ?u32 = null, sidechain: ?SidechainRun = null };
pub const Report = struct {
    pub fn jsonStringify(self: @This(), j: anytype) !void {
        try j.beginObject();
        inline for (std.meta.fields(@This())) |field| {
            if (comptime std.mem.eql(u8, field.name, "fixed_meter")) {
                if (self.fixed_meter) |facts| {
                    try j.objectField(field.name);
                    try j.write(facts);
                }
            } else {
                try j.objectField(field.name);
                try j.write(@field(self, field.name));
            }
        }
        try j.endObject();
    }

    schema: []const u8 = "bugu.sme.scene-project-report/v3",
    result: []const u8 = "failed",
    constant_tempo: ?wire.constant_tempo.Facts = null,
    fixed_meter: ?wire.constant_tempo.FixedMeterFacts = null,
    held_loop_boundary: bool = false,
    loop_boundary_frame: ?u64 = null,
    loop_post_boundary_frames: u64 = 0,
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
    resolved_state_ids: []const u64 = &.{},
    resolved_transition_ids: []const u64 = &.{},
    resolved_segment_ids: []const u64 = &.{},
    route_state_ids: []const u64 = &.{},
    route_edge_ids: []const u64 = &.{},
    initial_state_id: u64 = 0,
    state_count: usize = 0,
    edge_count: usize = 0,
    route_state_count: usize = 0,
    route_edge_count: usize = 0,
    expected_action_count: usize = 0,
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
    warnings: struct { silent_or_low_rms: bool = false, clipped_samples: bool = false } = .{},
    oracle_scope: []const u8 = "bounded authored graph execution; raw metrics are not an independent PCM oracle or realtime qualification",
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
/// Check the acquired directory handle, not a caller-supplied path. This is a
/// read-only boundary check, not proof of exclusive ownership against same-UID
/// actors that can rename or replace names before handle acquisition.
pub fn verifyPrivateOutputDirectory(selected_io: std.Io, directory: std.Io.Dir) !void {
    if (comptime @hasDecl(std.Io.File.Permissions, "toMode")) {
        const mode = (try directory.stat(selected_io)).permissions.toMode() & 0o777;
        if (mode != 0o700) return error.AccessDenied;
    } else return error.OperationUnsupported;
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
            // Reservation is trusted until mkdir/open acquires the handle;
            // this does not prevent a malicious same-UID actor renaming names.
            const permissions = if (comptime @hasDecl(std.Io.File.Permissions, "fromMode")) std.Io.File.Permissions.fromMode(0o700) else return error.OperationUnsupported;
            try parent.createDir(io, current.name, permissions);
            const output = try parent.openDir(io, current.name, .{ .follow_symlinks = false });
            errdefer output.close(io);
            try verifyPrivateOutputDirectory(io, output);
            return output;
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
    var seen: u8 = 0;
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        var found = false;
        for (bundle.filenames, 0..) |name, i| if (std.mem.eql(u8, entry.name, name)) {
            const bit = @as(u8, 1) << @as(u3, @intCast(i));
            if (seen & bit != 0) return error.UnexpectedBundleEntry;
            seen |= bit;
            found = true;
            break;
        };
        if (!found) return error.UnexpectedBundleEntry;
        const file = try openInputLeaf(dir, entry.name);
        defer file.close(io);
        if ((try file.stat(io)).kind != .file) return error.InvalidInputFile;
    }
    if (seen != 31) return error.IncompleteBundle;
}
fn validateOverlayInventory(dir: std.Io.Dir, sidechain_mode: bool) !void {
    const names: []const []const u8 = if (sidechain_mode) &sidechain_bundle.filenames else &overlay_bundle.filenames;
    const directory_bit = @as(u8, 1) << @as(u3, @intCast(names.len));
    var seen: u8 = 0;
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, "scene")) {
            if (seen & directory_bit != 0) return error.UnexpectedBundleEntry;
            const nested = try dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false });
            defer nested.close(io);
            try validateBundleInventory(nested);
            seen |= directory_bit;
            continue;
        }
        var found = false;
        for (names, 0..) |name, i| if (std.mem.eql(u8, entry.name, name)) {
            const bit = @as(u8, 1) << @as(u3, @intCast(i));
            if (seen & bit != 0) return error.UnexpectedBundleEntry;
            const file = try openInputLeaf(dir, name);
            defer file.close(io);
            if ((try file.stat(io)).kind != .file) return error.InvalidInputFile;
            seen |= bit;
            found = true;
            break;
        };
        if (!found) return error.UnexpectedBundleEntry;
    }
    if (seen != (directory_bit << 1) - 1) return error.IncompleteOverlayBundle;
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
    const saved = try readInputAt(dir, name, bytes.len);
    defer a.free(saved);
    if (!std.mem.eql(u8, &digest(saved), &digest(bytes))) return error.OutputHashMismatch;
    written.* += bytes.len;
    return .{ .name = name, .bytes = bytes.len, .sha256 = digest(saved) };
}
fn boundedJson(value: anytype, limit: usize) ![]u8 {
    const buffer = try a.alloc(u8, limit);
    defer a.free(buffer);
    var writer = std.Io.Writer.fixed(buffer);
    var stringify: std.json.Stringify = .{ .writer = &writer, .options = .{ .whitespace = .indent_2, .emit_null_optional_fields = true } };
    try safeJson(value, "", &stringify);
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
pub fn execute(init: std.process.Init, args: Args) !Outcome {
    return executeMode(init, args, .scene);
}
/// Separate executable/entry only. The legacy CLI and inventory stay strict.
pub fn executeOverlay(init: std.process.Init, args: Args) !Outcome {
    return executeMode(init, args, .overlay);
}
pub fn executeConstantTempoOverlay(init: std.process.Init, args: Args) !Outcome {
    return executeMode(init, args, .constant_tempo_overlay);
}
pub fn executeConstantTempoSidechain(init: std.process.Init, args: Args) !Outcome {
    return executeMode(init, args, .constant_tempo_sidechain);
}
pub fn executeSidechain(init: std.process.Init, args: Args) !Outcome {
    return executeMode(init, args, .sidechain);
}
/// Admission checks the linked runtime's actual copied DSP facts, not a
/// self-reported envelope digest. This is not a binary identity certificate.
fn validateSidechainRuntimeContract(config: Session.FixedSidechainConfig) !void {
    const actual = try Session.fixedSidechainDspFacts(config);
    const fixed = sidechain_bundle.sidechain.Fixed;
    const preset = actual.compressor;
    if (actual.sample_rate != fixed.sample_rate_hz or actual.bus_ids.len != fixed.bus_count or actual.edges.len != fixed.edge_count or actual.effect_count != 1 or actual.effect_bus != actual.bus_ids[0] or actual.detector_bus != actual.bus_ids[1] or actual.output_bus != actual.bus_ids[2] or actual.bypass != !config.sidechain_enabled) return error.SidechainRuntimeContractMismatch;
    for (actual.layouts, 0..) |layout, i| {
        if (!rt.channel_layout.ChannelLayout.eql(layout, rt.channel_layout.stereo) or layout.count != fixed.channels or actual.mutes[i]) return error.SidechainRuntimeContractMismatch;
        for (actual.channel_gains[i]) |gain| if (gain != 1) return error.SidechainRuntimeContractMismatch;
        const expected_gain: f32 = if (i == 0) std.math.pow(f32, 10, @as(f32, @floatFromInt(config.music_gain_db)) / 20) else 1;
        if (actual.gains[i] != expected_gain) return error.SidechainRuntimeContractMismatch;
    }
    for (actual.edges, 0..) |edge, i| if (edge.source != actual.bus_ids[i] or edge.destination != actual.output_bus or edge.gain != fixed.edge_gain or edge.matrix != null or edge.route_group != 0 or !edge.route_selected) return error.SidechainRuntimeContractMismatch;
    if (preset.sample_rate != fixed.sample_rate_hz or preset.detector_mode != .peak or preset.peak_window_frames != fixed.detector_peak_window_frames or preset.rms_window_frames != fixed.detector_rms_window_frames or preset.meter_window_frames != fixed.meter_window_frames or preset.threshold_dbfs != fixed.threshold_db or preset.ratio != fixed.ratio or preset.knee_db != fixed.knee_db or preset.attack_frames != fixed.attack_frames or preset.hold_frames != fixed.hold_frames or preset.release_frames != fixed.release_frames or preset.lookahead_frames != fixed.lookahead_frames or preset.makeup_db != fixed.makeup_db or preset.signal_cap_db != fixed.signal_cap_db or preset.automation_cap_db != fixed.automation_cap_db or preset.combined_cap_db != fixed.combined_cap_db or preset.weights != null) return error.SidechainRuntimeContractMismatch;
    if (actual.mono_to_stereo.input.count != 1 or actual.mono_to_stereo.output.count != 2 or actual.mono_to_stereo.coefficients[0][0] != @as(f32, 0.70710678) or actual.mono_to_stereo.coefficients[1][0] != @as(f32, 0.70710678)) return error.SidechainRuntimeContractMismatch;
}
const Mode = enum { scene, overlay, sidechain, constant_tempo_overlay, constant_tempo_sidechain, authored };
pub fn executeAuthored(init: std.process.Init, args: Args) !Outcome {
    return executeMode(init, args, .authored);
}
fn executeMode(init: std.process.Init, args: Args, mode: Mode) !Outcome {
    if (executing.swap(true, .acq_rel)) return error.SceneRunnerAlreadyActive;
    const owner = createBudgetOwner() catch |err| {
        executing.store(false, .release);
        return err;
    };
    const outcome = executeWithBudget(init, args, owner.budget, mode) catch |err| {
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

const AuthoredLifecycle = struct {
    scope: []const u8 = "actual_control_observations_before_requests_and_conservative_post_stop_bound",
    before_requests: [4]?Session.SceneSourceObservation = @splat(null),
    request_tickets: [4]?music.MusicRequestTicketV1 = @splat(null),
    outgoing_retired_observed_frames: [2]?u64 = @splat(null),
    outgoing_cursor_upper_bounds: [2]?u64 = @splat(null),
    overlay_acknowledged_frame: ?u64 = null,
    overlay_first_prepare: ?Session.OverlayFirstPrepare = null,
    final_render_frame: ?u64 = null,
    final_source_cursor: ?u64 = null, // Source is retired; never fabricate a cursor.
    post_stop_cursor_upper_bound: ?u64 = null,
    no_first_loop_seam: bool = false,
};
const Host = struct {
    authored_lifecycle: AuthoredLifecycle = .{},
    session: *Session,
    resolved: bundle.Resolved,
    worker: Worker,
    provider: *music.BankSourceProviderV2,
    report: *Report,
    pcm: []f32,
    bank: ?music.MusicBankRefV1 = null,
    load_ticket: ?music.MusicLoadTicketV1 = null,
    worker_custody_clear: bool = false,
    state_ids: [8]u64 = @splat(0),
    segment_ids: [8]u64 = @splat(0),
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
    overlay: ?OverlayRun = null,
    overlay_ticket: ?Session.OverlayTicket = null,
    fn create(bytes: []const u8, resolved: bundle.Resolved, report: *Report, pcm: []f32, overlay: ?OverlayRun, authored_config: ?Session.AuthoredTimingConfigV1) !*Host {
        const self = try a.create(Host);
        errdefer a.destroy(self);
        // This facade requires a startup-owned event sample. It is never posted
        // here and is not source music or an imitation of a Lantern recording.
        const provider = try music.BankSourceProviderV2.create(a, bytes, .{});
        errdefer provider.destroy() catch unreachable;
        try t.expect(provider.stream_count == 16);
        var admission = resolved.admission;
        if (overlay != null) {
            if (resolved.authored_timing == null and (resolved.cue_exit_timing or resolved.fixed_meter != null)) return error.UnsupportedOverlayCueTiming;
            if (overlay.?.constant_bpm) |bpm| {
                if (resolved.constant_tempo == null or resolved.constant_tempo.?.bpm != bpm) return error.OverlayTempoMismatch;
            } else if (resolved.constant_tempo != null) return error.UnsupportedOverlayCueTiming;
            var voice = admission.voice;
            voice.max_real_voices = 9;
            voice.max_groups = 3;
            voice.max_stingers = 1;
            admission = try rt.virtual_voice.admitWithPlatform(admission.platform, voice);
        }
        if (overlay) |value| if (value.sidechain) |fixed| try validateSidechainRuntimeContract(fixed.config);
        const session = if (resolved.authored_timing != null) try Session.createSceneAuthoredTimingV1(a, configuration, admission, resolved.transition_ids[0..resolved.graph.edge_count], .{
            .timing = authored_config orelse return error.MissingAuthoredPolicy,
            .overlay = if (overlay) |value| .{ .event_id = value.verified.definition.stinger_id, .mono_48k_samples = value.pcm } else null,
            .fixed_sidechain = if (overlay) |value| (if (value.sidechain) |fixed| fixed.config else null) else null,
        }) else if (overlay) |value| (if (value.sidechain) |fixed| (if (value.constant_bpm) |bpm| try Session.createSceneConstantTempoStingerSidechainV1(a, configuration, admission, .{ .event_id = value.verified.definition.stinger_id, .mono_48k_samples = value.pcm }, resolved.transition_ids[0..resolved.graph.edge_count], bpm, fixed.config) else try Session.createSceneStingerSidechainV1(a, configuration, admission, .{ .event_id = value.verified.definition.stinger_id, .mono_48k_samples = value.pcm }, resolved.transition_ids[0..resolved.graph.edge_count], fixed.config)) else if (value.constant_bpm) |bpm| try Session.createSceneConstantTempoStingerStreamCrossfadeV3(a, configuration, admission, .{ .event_id = value.verified.definition.stinger_id, .mono_48k_samples = value.pcm }, resolved.transition_ids[0..resolved.graph.edge_count], bpm) else try Session.createSceneStingerStreamCrossfadeV3(a, configuration, admission, .{ .event_id = value.verified.definition.stinger_id, .mono_48k_samples = value.pcm }, resolved.transition_ids[0..resolved.graph.edge_count])) else if (resolved.fixed_meter != null) try Session.createSceneFixedMeterStreamCrossfadeV1(a, configuration, resolved.admission, .{ .event_id = 17, .mono_48k_samples = &.{0} }, resolved.transition_ids[0..resolved.graph.edge_count]) else if (resolved.constant_tempo) |tempo| try Session.createSceneConstantTempoStreamCrossfadeV3(a, configuration, resolved.admission, .{ .event_id = 17, .mono_48k_samples = &.{0} }, resolved.transition_ids[0..resolved.graph.edge_count], tempo.bpm) else if (resolved.cue_exit_timing) try Session.createSceneCueTimedStreamCrossfadeV3(a, configuration, resolved.admission, .{ .event_id = 17, .mono_48k_samples = &.{0} }, resolved.transition_ids[0..resolved.graph.edge_count]) else try Session.createSceneStreamCrossfadeV3(a, configuration, resolved.admission, .{ .event_id = 17, .mono_48k_samples = &.{0} }, resolved.transition_ids[0..resolved.graph.edge_count]);
        self.* = .{ .session = session, .resolved = resolved, .worker = .{ .session = session }, .provider = provider, .report = report, .pcm = pcm, .started = std.Io.Clock.awake.now(io), .overlay = overlay };
        if (self.overlay) |*value| value.pcm = &.{};
        return self;
    }
    fn triggerOverlayAtFrame(self: *Host) !void {
        const value = self.overlay orelse return;
        if (self.shutdown_started or value.fact.submitted_frame != null) return;
        const frame = self.report.rendered_frames;
        if (frame < value.verified.trigger_at_frame) return;
        if (frame != value.verified.trigger_at_frame) return error.OverlayTriggerFrameMissed;
        const reference = self.bank orelse return error.OverlayTriggerBeforeMusic;
        // Busy/invalid admission is a visible failure. Never postpone a request
        // and label the later frame as the originally requested timestamp.
        const ticket = try self.session.triggerOverlay(reference, value.verified.definition.stinger_id, switch (value.verified.definition.sync) {
            .immediate => .immediate,
            .next_beat => .next_beat,
            .next_bar => .next_bar,
        });
        self.overlay_ticket = ticket;
        value.fact.submitted_frame = frame;
        value.fact.ticket_serial = ticket.serial;
        value.fact.binding_serial = ticket.binding.binding_serial;
        value.fact.asset_generation = ticket.binding.bank.asset_generation;
        value.fact.transport_epoch = ticket.transport_epoch;
        value.fact.device_epoch = ticket.device_epoch;
    }
    fn collectOverlay(self: *Host) !void {
        const ticket = self.overlay_ticket orelse return;
        const fact = self.overlay.?.fact;
        const result = try self.session.overlayLifetime(ticket);
        if (self.resolved.authored_timing != null) {
            const preparation = try self.session.overlayFirstPrepare(ticket);
            if (self.authored_lifecycle.overlay_first_prepare) |prior| {
                if (preparation == null or !std.meta.eql(prior, preparation.?)) return error.AuthoredPrepareIdentityChanged;
            } else if (preparation) |observed| self.authored_lifecycle.overlay_first_prepare = observed;
        }
        if (result.accepted) |accepted| {
            fact.accepted_frame = accepted.accepted_control_frame;
            fact.accepted_control_tick = accepted.control_tick;
            fact.accepted_input_order = accepted.input_order;
        }
        if (result.start_phase) |phase| {
            fact.effective_frame = phase.effective_frame;
            fact.phase_context = phase.token.context.value();
            fact.phase_transport_epoch = phase.token.transport_epoch.value();
            fact.phase_asset_generation = phase.token.asset_generation.value();
            fact.phase_plan_id = phase.token.plan_id.value();
            fact.phase_id = phase.token.phase_id.value();
            fact.phase_plan_epoch = phase.token.plan_epoch.value();
        }
        if (result.terminal) |terminal| {
            fact.terminal_reason = @tagName(terminal.reason);
            fact.boundary_frame = terminal.boundary_frame;
            fact.last_sample_frame = terminal.last_sample_frame;
        }
        if (result.preparation_failure) |failure| fact.preparation_failure = @tagName(failure);
        if (result.physical_drained) {
            fact.drained_observed_frame = self.report.rendered_frames;
            try self.session.acknowledgeOverlay(ticket);
            fact.acknowledged = true;
            if (self.resolved.authored_timing != null) self.authored_lifecycle.overlay_acknowledged_frame = self.report.rendered_frames;
            self.overlay_ticket = null;
        }
    }
    fn tick(self: *Host) !void {
        if (self.started.durationTo(std.Io.Clock.awake.now(io)).nanoseconds >= 180 * std.time.ns_per_s) return error.FixedCaseWallBudgetExceeded;
        if (self.ticks >= max_control_ticks) return error.FixedControlBudgetExceeded;
        self.ticks += 1;
        _ = try self.session.controlTick(rt.max_control_drain);
        try self.collectOverlay();
    }
    fn step(self: *Host) !void {
        try self.triggerOverlayAtFrame();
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
        try t.expect(resources.live_instances <= (if (self.overlay != null) @as(u32, 9) else @as(u32, 8)) and resources.prepared_stream_windows <= 8);
    }
    fn load(self: *Host, bytes: []const u8) !void {
        const ticket = try self.session.loadDirectStreamCrossfade(bytes, self.provider.provider());
        self.load_ticket = ticket;
        for (0..48) |_| {
            _ = try self.worker.one();
            const loaded = try self.session.pollLoad(ticket);
            if (loaded == .ready) {
                if (self.overlay) |value| if (value.sidechain) |fixed| {
                    const actual = try self.session.fixedSidechainStatus();
                    if (!actual.installed or actual.install_phase == null or actual.install_phase.?.outcome != .executed or actual.failure != null) return error.SidechainInstallNotExecuted;
                    fixed.fact.installed = SidechainStateFact.from(actual);
                };
                self.bank = loaded.ready.bank;
                try self.session.acknowledgeLoad(ticket);
                self.load_ticket = null;
                try t.expect(self.provider.counts.binds == 1 and self.provider.counts.opened == 16 and self.provider.counts.live == 16);
                return;
            }
            try t.expect(loaded == .pending);
            try self.tick();
            if (self.overlay) |value| if (value.sidechain != null) {
                const graph = try self.session.fixedSidechainStatus();
                if (graph.failure != null) return error.SidechainLoadFailed;
                if (graph.install_submitted or graph.installed) try self.step();
            };
        }
        return error.LoadNotReadyWithinBudget;
    }
    fn waitRequest(self: *Host, ticket: music.MusicRequestTicketV1, operation: @FieldType(RequestFact, "operation"), submitted: u64, runner: *Runner, deadline_frame: u64, action_id: u32) !?music.PhaseReceipt {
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
                        recorded.phase_context = terminal.executed.token.context.value();
                        recorded.phase_transport_epoch = terminal.executed.token.transport_epoch.value();
                        recorded.phase_plan_id = terminal.executed.token.plan_id.value();
                        recorded.phase_plan_epoch = terminal.executed.token.plan_epoch.value();
                        recorded.phase_id = terminal.executed.token.phase_id.value();
                        recorded.phase_asset_generation = terminal.executed.token.asset_generation.value();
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
        try t.expect(phase.token.transport_epoch.value() == snapshot.transport_epoch);
        const state = try self.resolved.state(snapshot.committed_state.value());
        return .{ .state_id = state.id, .track_count = state.track_count, .entry_frame = phase.effective_frame, .compare_start_frame = phase.effective_frame + 1024, .segment_id = snapshot.committed_segment.value(), .asset_generation = self.bank.?.asset_generation, .transport_epoch = snapshot.transport_epoch };
    }
    fn waitSettled(self: *Host, runner: *Runner, deadline_frame: u64) !u64 {
        for (0..max_render_quanta) |_| {
            if (self.report.rendered_frames > deadline_frame) return error.ScriptActionDeadlineExceeded;
            const progress = try self.session.sceneProgress(self.bank.?);
            if (progress.settled) {
                // This is the facade's actual group/window retirement proof,
                // not a delay or the target onset receipt relabelled complete.
                var expected_windows: u32 = 0;
                const segment_id = self.stages[self.stage_count - 1].segment_id;
                for (self.resolved.sources[0..self.resolved.source_count]) |source| if (source.segment_id == segment_id) {
                    expected_windows += 1;
                };
                try t.expect(progress.window_count == expected_windows and progress.source_incarnation != 0);
                self.settled_window_count = progress.window_count;
                try t.expect(try runner.settledV3(progress, expected_windows, segment_id));
                try self.drainCompletions();
                return progress.render_frame;
            }
            try self.step();
        }
        return error.SceneNotSettledWithinBudget;
    }
    fn play(self: *Host, program: Program) !void {
        const original_session = self.session;
        const original_bank = self.bank.?;
        const initial_binding = try self.session.bindingIdentity();
        var runner = try Runner.init(program, original_bank);
        while (!runner.isComplete()) {
            try self.triggerOverlayAtFrame();
            const action = (try runner.next(self.report.rendered_frames)) orelse {
                try self.step();
                continue;
            };
            const submitted = self.report.rendered_frames;
            if (self.resolved.authored_timing != null) {
                if (action.operation != .start and submitted != action.at_frame) return error.AuthoredRequestFrameMissed;
                if (action.action_id < 1 or action.action_id > 4) return error.InvalidActionOrder;
                self.authored_lifecycle.before_requests[action.action_id - 1] = try self.session.sceneSourceObservation(original_bank);
                if (action.operation != .start) {
                    const observed = self.authored_lifecycle.before_requests[action.action_id - 1] orelse return error.AuthoredSourceNotObserved;
                    if (observed.loop_epoch != 0 or observed.cursor >= self.resolved.authored_timing.?.loop_frames) return error.AuthoredLoopSeamReached;
                }
            }
            if (self.resolved.authored_timing != null and action.operation == .state and self.overlay != null and !self.overlay.?.fact.acknowledged) return error.AuthoredSceneBeforeOverlayAcknowledged;
            if (action.operation == .start) if (self.overlay) |value| if (value.sidechain) |fixed| {
                const installed = fixed.fact.installed orelse return error.SidechainInstallNotExecuted;
                if (installed.install_phase.?.effective_frame >= submitted) return error.SidechainStartBeforeInstall;
            };
            const ticket = switch (action.operation) {
                .start => try self.session.start(original_bank, action.state.?),
                .state => try self.session.requestSceneState(original_bank, action.state.?),
                .stop => try self.session.stop(original_bank),
            };
            if (self.resolved.authored_timing != null) self.authored_lifecycle.request_tickets[action.action_id - 1] = ticket;
            try runner.submitted(ticket, submitted);
            const operation: @FieldType(RequestFact, "operation") = switch (action.operation) {
                .start => .start,
                .state => .state,
                .stop => .stop,
            };
            const phase = (try self.waitRequest(ticket, operation, submitted, &runner, action.deadline_frame, action.action_id)).?;
            if (action.operation == .stop) {
                try t.expect(self.stage_count == self.resolved.route.state_count and self.transition_count == self.resolved.route.edge_count);
                self.stages[self.stage_count - 1].compare_end_frame = submitted;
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
                try t.expect(snapshot.committed_segment.value() == (try self.resolved.state(action.state.?.value())).segment_id);
                if (action.operation == .state) {
                    try t.expect(index > 0 and self.transition_count < self.transitions.len);
                    const previous = &self.stages[index - 1];
                    try t.expect(phase.effective_frame == previous.entry_frame + (if (self.resolved.authored_timing != null) self.resolved.authored_exit_frames[self.resolved.graph.stateIndex(previous.state_id).?] else if (self.resolved.fixed_meter) |meter| meter.bar_frames else if (self.resolved.constant_tempo) |tempo| tempo.bar_frames else try wire.cue_timing.stateExit(self.resolved.cue_timings[0..self.resolved.graph.state_count], previous.state_id)));
                    previous.compare_end_frame = phase.effective_frame;
                    self.stages[index].compare_start_frame = phase.effective_frame + fade_frames;
                    const onset = try self.session.shutdownStatus();
                    try t.expect(onset.retired_music_groups > 0);
                    const settled_frame = try self.waitSettled(&runner, action.deadline_frame);
                    self.requests[self.request_count - 1].settled_frame = settled_frame;
                    if (self.resolved.authored_timing != null) {
                        self.authored_lifecycle.outgoing_retired_observed_frames[index - 1] = settled_frame;
                        const prior = self.authored_lifecycle.before_requests[index] orelse return error.AuthoredSourceNotObserved;
                        if (settled_frame < prior.frame) return error.StaleObservation;
                        const bound = try std.math.add(u64, prior.cursor, settled_frame - prior.frame);
                        self.authored_lifecycle.outgoing_cursor_upper_bounds[index - 1] = bound;
                        if (prior.loop_epoch != 0 or bound >= self.resolved.authored_timing.?.loop_frames) return error.AuthoredLoopSeamReached;
                    }
                    try t.expect(settled_frame >= phase.effective_frame + fade_frames);
                    self.transitions[self.transition_count] = .{
                        .edge_id = self.resolved.route.edge_ids[index - 1],
                        .request_id = ticket.request_id,
                        .from_state = previous.state_id,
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
        if (self.overlay) |value| {
            try self.collectOverlay();
            if (value.fact.submitted_frame == null or value.fact.effective_frame == null or !value.fact.acknowledged or value.fact.preparation_failure != null) return error.OverlayExecutionIncomplete;
        }
        try t.expect(self.request_count == program.count and self.report.script_actions_completed == program.count);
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
            try self.collectOverlay();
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
            if (self.load_ticket == null and self.overlay_ticket == null and !status.overlay_occupied and drain.control_drained and drain.load_transactions == 0 and drain.active_music_groups == 0 and drain.retired_music_groups == 0 and drain.sample_leases == 0 and drain.provider_sources == 0 and !drain.source_close_pending and binding.current == null) {
                if (self.overlay) |value| if (value.sidechain) |fixed| {
                    const graph = try self.session.fixedSidechainStatus();
                    fixed.fact.retired = SidechainStateFact.from(graph);
                    fixed.fact.pending_plans_at_close = drain.pending_plans;
                    fixed.fact.overlay_slot_at_close = status.overlay_occupied;
                    if (graph.failure != null) return error.SidechainCleanupFailed;
                    if (graph.installed or graph.graphs != 0 or graph.routes != 0 or graph.batches != 0 or graph.reserved_bytes != 0 or graph.graph_dsp_charged_bytes != 0 or graph.graph_allocation_bytes != 0 or graph.bus_metadata_bytes != 0 or drain.pending_plans != 0) return error.SidechainCleanupNotDrained;
                    if (fixed.fact.installed != null and graph.retirement == null) return error.SidechainRetirementNotObserved;
                    if (graph.retirement) |retirement| {
                        if (retirement.kind == .scheduled) {
                            const phase = graph.retire_phase orelse return error.SidechainRetirementNotObserved;
                            if (phase.outcome != .executed) return error.SidechainRetirementNotExecuted;
                        }
                    }
                };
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

/// Runtime, worker/session custody, and filesystem publication are distinct.
/// Presence of a WAV or a passed report is not a process success receipt.
pub const WindowsResult = struct {
    runtime: enum { not_run, passed, failed } = .not_run,
    custody: enum { none, closed, unknown } = .none,
    publication_attempted: bool = false,
    publication: windows_writer.Outcome = .{ .reason = "NotAttempted" },
};
pub const Args = struct {
    output: []const u8,
    bundle_dir: []const u8,
    hold_loop_boundary: bool = false,
    windows_result: ?*WindowsResult = null,
    windows_fault: windows_writer.Fault = .none,
};
pub const Outcome = struct { passed: bool, error_name: ?[]const u8, cleanup_error: ?[]const u8, custody_closed: bool };

/// Windows ordinary host only. Directory and all five ordinary files remain
/// acquired through playback and the private publication transaction.
const WindowsRun = struct {
    source: windows_writer.Chain,
    destination: windows_writer.Chain,
    policy: *windows_writer.c.BuguPrivatePolicy,
    leaf: []const u8,
    files: [bundle.filenames.len]windows_writer.CapturedRead = undefined,
    count: usize = 0,

    fn acquire(args: Args) !WindowsRun {
        if (args.output.len < 4 or args.output.len > 4096) return error.InvalidOutputPath;
        const split = std.mem.lastIndexOfAny(u8, args.output, "/\\") orelse return error.InvalidOutputPath;
        const parent = args.output[0..if (split == 2) split + 1 else split];
        const leaf = args.output[split + 1 ..];
        try windows_writer.validateLeaf(leaf);
        var source = try windows_writer.Chain.acquire(args.bundle_dir);
        errdefer source.deinit();
        var dest = try windows_writer.Chain.acquire(parent);
        errdefer dest.deinit();
        try windows_writer.Chain.requireDisjoint(&source, &dest, source.dir());
        const native = windows_writer.c;
        const policy = native.bugu_writer_policy_new() orelse return error.PrivatePolicyInitFailed;
        errdefer native.bugu_writer_policy_free(policy);
        var id: native.BuguPrivateIdentity = undefined;
        if (native.bugu_private_inspect(policy, dest.handle(), 1, &id) == 0) return error.UnsupportedWindowsPublication;
        var self: WindowsRun = .{ .source = source, .destination = dest, .policy = policy, .leaf = leaf };
        errdefer for (self.files[0..self.count]) |*member| member.deinit(a, false);
        const caps = [_]usize{ max_bank_bytes, wire.max_policy_bytes, max_script_bytes, wire.max_provenance_bytes, bundle.max_manifest_bytes };
        try self.checkInventory();
        for (bundle.filenames, caps, &self.files) |name, cap, *member| {
            member.* = try windows_writer.CapturedRead.acquire(a, source.handle(), name, cap);
            self.count += 1;
        }
        try self.verify();
        return self;
    }
    fn deinit(self: *WindowsRun, retain_bank: bool) void {
        // Unknown Worker custody retains the actual bank allocation. Files
        // are only a captured startup capability; Worker uses copied memory.
        for (self.files[0..self.count], 0..) |*file, index| file.deinit(a, retain_bank and index == 0);
        windows_writer.c.bugu_writer_policy_free(self.policy);
        self.destination.deinit();
        self.source.deinit();
    }
    fn checkInventory(self: *const WindowsRun) !void {
        var seen: u8 = 0;
        // Use a separately acquired iterator relative to the held root, not
        // a path re-open or the minimally privileged ancestor handle itself.
        var directory = try self.source.dir().openDir(io, ".", .{ .iterate = true, .follow_symlinks = false });
        defer directory.close(io);
        var iter = directory.iterate();
        while (try iter.next(io)) |entry| {
            if (entry.kind != .file) return error.UnexpectedBundleEntry;
            const index = for (bundle.filenames, 0..) |name, i| {
                if (std.mem.eql(u8, name, entry.name)) break i;
            } else return error.UnexpectedBundleEntry;
            const bit = @as(u8, 1) << @as(u3, @intCast(index));
            if (seen & bit != 0) return error.UnexpectedBundleEntry;
            seen |= bit;
        }
        if (seen != 31) return error.IncompleteBundle;
    }
    fn verify(self: *const WindowsRun) !void {
        try windows_writer.Chain.requireDisjoint(&self.source, &self.destination, self.source.dir());
        try self.checkInventory();
        for (self.files[0..self.count]) |*member| try member.verify(self.source.handle());
    }
    fn validate(raw: *anyopaque, selected_io: std.Io, root: std.Io.Dir) !void {
        _ = selected_io;
        _ = root; // prepared writer already checks complete output IDs, bytes, DACL & inventory
        const self: *WindowsRun = @ptrCast(@alignCast(raw));
        try self.verify();
    }
};

/// Existing POSIX path writes synchronously. Windows keeps references to
/// already owned artifact buffers (no second WAV copy), then publishes the
/// complete bounded plan with the held private writer.
const OutputSink = struct {
    directory: ?std.Io.Dir,
    files: [12]windows_writer.File = undefined,
    count: usize = 0,
    fn write(self: *OutputSink, name: []const u8, bytes: []const u8, written: *usize) !Artifact {
        if (self.directory) |dir| return writeFresh(dir, name, bytes, written);
        if (bytes.len > max_output_bytes or written.* > max_output_bytes - bytes.len or self.count == self.files.len) return error.OutputBudgetExceeded;
        self.files[self.count] = .{ .path = name, .bytes = bytes };
        self.count += 1;
        written.* += bytes.len;
        return .{ .name = name, .bytes = bytes.len, .sha256 = digest(bytes) };
    }
};

fn executeWithBudget(init: std.process.Init, args: Args, budget: *Budget, mode: Mode) !Outcome {
    if (args.windows_result != null and mode != .scene) return error.UnsupportedWindowsPublication;
    if (mode == .authored) return executeAuthoredWithBudget(init, args, budget);
    if (args.hold_loop_boundary and mode != .scene) return error.UnsupportedCapability;
    const overlay_mode = mode != .scene;
    const constant_sidechain_mode = mode == .constant_tempo_sidechain;
    const sidechain_mode = mode == .sidechain or constant_sidechain_mode;
    const constant_overlay_mode = mode == .constant_tempo_overlay;
    io = init.io;
    a = budget.allocator();
    var windows: ?WindowsRun = null;
    if (args.windows_result) |terminal| {
        terminal.* = .{};
        if (comptime builtin.os.tag != .windows) return error.UnsupportedWindowsPublication;
        if (mode != .scene or args.hold_loop_boundary) return error.UnsupportedWindowsPublication;
        if (comptime builtin.os.tag == .windows) windows = try WindowsRun.acquire(args);
    } else if (comptime builtin.os.tag == .windows) return error.UnsupportedWindowsPublication;
    defer if (comptime builtin.os.tag == .windows) if (windows) |*ctx| {
        ctx.deinit(args.windows_result.?.custody == .unknown);
    };
    const root = if (comptime builtin.os.tag == .windows)
        if (windows) |*ctx| ctx.source.dir() else return error.UnsupportedWindowsPublication
    else
        try openInputBundle(args.bundle_dir);
    defer if (windows == null) root.close(io);
    if (overlay_mode) try validateOverlayInventory(root, sidechain_mode);
    const input_bundle = if (windows != null) root else try root.openDir(io, if (overlay_mode) "scene" else ".", .{ .iterate = true, .follow_symlinks = false });
    defer if (windows == null) input_bundle.close(io);
    if (windows == null) try validateBundleInventory(input_bundle);
    const output = if (windows != null) null else try createOutputDir(args.output, root);
    defer if (output) |dir| dir.close(io);
    var sink: OutputSink = .{ .directory = output };
    var report: Report = .{ .held_loop_boundary = args.hold_loop_boundary };
    if (args.hold_loop_boundary) {
        report.schema = "bugu.sme.scene-loop-witness-report/v1";
        report.oracle_scope = "explicit held-initial-state program after full bundle verification; source script is verified but not executed; actual PCM across four-bar media wrap requires independent oracle";
    }
    const manifest_bytes = if (windows) |*ctx| ctx.files[4].bytes else try readInputAt(input_bundle, bundle.manifest_filename, bundle.max_manifest_bytes);
    defer if (windows == null) a.free(manifest_bytes);
    const policy_bytes = if (windows) |*ctx| ctx.files[1].bytes else try readInputAt(input_bundle, bundle.policy_filename, wire.max_policy_bytes);
    defer if (windows == null) a.free(policy_bytes);
    const provenance_bytes = if (windows) |*ctx| ctx.files[3].bytes else try readInputAt(input_bundle, bundle.provenance_filename, wire.max_provenance_bytes);
    defer if (windows == null) a.free(provenance_bytes);
    const script_bytes = if (windows) |*ctx| ctx.files[2].bytes else try readInputAt(input_bundle, bundle.script_filename, max_script_bytes);
    defer if (windows == null) a.free(script_bytes);
    const envelope_bytes = if (overlay_mode) try readInputAt(root, "envelope.json", overlay_bundle.max_manifest_bytes) else null;
    defer if (envelope_bytes) |bytes| a.free(bytes);
    const project_bytes = if (overlay_mode) try readInputAt(root, "project.toml", overlay_bundle.max_project_bytes) else null;
    defer if (project_bytes) |bytes| a.free(bytes);
    const definition_bytes = if (overlay_mode) try readInputAt(root, "overlay.json", overlay_bundle.overlay.max_document_bytes) else null;
    defer if (definition_bytes) |bytes| a.free(bytes);
    const audio_bytes = if (overlay_mode) try readInputAt(root, "overlay.wav", overlay_bundle.max_audio_bytes) else null;
    defer if (audio_bytes) |bytes| a.free(bytes);
    const sidechain_bytes = if (sidechain_mode) try readInputAt(root, "sidechain.json", sidechain_bundle.max_sidechain_bytes) else null;
    defer if (sidechain_bytes) |bytes| a.free(bytes);
    const verified_bank = if (sidechain_mode) try readInputAt(input_bundle, bundle.bank_filename, max_bank_bytes) else null;
    defer if (verified_bank) |bytes| a.free(bytes);
    const tempo_sidechain_verified = if (constant_sidechain_mode) try tempo_sidechain_bundle.verify(a, .{ .envelope = envelope_bytes.?, .project = project_bytes.?, .sidechain = sidechain_bytes.?, .overlay = definition_bytes.?, .audio = audio_bytes.?, .scene_manifest = manifest_bytes, .scene_bank = verified_bank.?, .scene_policy = policy_bytes, .scene_script = script_bytes, .scene_provenance = provenance_bytes }) else null;
    const fixed_verified: ?sidechain_bundle.Verified = if (tempo_sidechain_verified) |value| .{ .definition = value.definition, .sidechain = value.sidechain, .trigger_at_frame = value.trigger_at_frame } else if (sidechain_mode) try sidechain_bundle.verify(a, .{ .envelope = envelope_bytes.?, .project = project_bytes.?, .sidechain = sidechain_bytes.?, .overlay = definition_bytes.?, .audio = audio_bytes.?, .scene_manifest = manifest_bytes, .scene_bank = verified_bank.?, .scene_policy = policy_bytes, .scene_script = script_bytes, .scene_provenance = provenance_bytes }) else null;
    const tempo_verified = if (constant_overlay_mode) try tempo_overlay_bundle.verify(a, .{ .envelope = envelope_bytes.?, .project = project_bytes.?, .overlay = definition_bytes.?, .audio = audio_bytes.?, .scene_manifest = manifest_bytes }) else null;
    const verified: ?overlay_bundle.Verified = if (fixed_verified) |value| .{ .definition = value.definition, .trigger_at_frame = value.trigger_at_frame } else if (tempo_verified) |value| .{ .definition = value.definition, .trigger_at_frame = value.trigger_at_frame } else if (overlay_mode) try overlay_bundle.verify(a, .{ .envelope = envelope_bytes.?, .project = project_bytes.?, .overlay = definition_bytes.?, .audio = audio_bytes.?, .scene_manifest = manifest_bytes }) else null;
    const overlay_pcm = if (verified) |value| try overlay_bundle.overlay.decode(a, &value.definition, audio_bytes.?) else null;
    defer if (overlay_pcm) |samples| a.free(samples);
    var overlay_fact: OverlayFact = .{};
    if (verified) |value| overlay_fact = .{ .envelope_sha256 = digest(envelope_bytes.?), .definition_sha256 = digest(definition_bytes.?), .audio_sha256 = digest(audio_bytes.?), .event_id = value.definition.stinger_id, .sync = @tagName(value.definition.sync), .requested_frame = value.trigger_at_frame };
    var sidechain_fact: SidechainFact = if (fixed_verified) |value| .{ .definition_sha256 = digest(sidechain_bytes.?), .dsp_contract_sha256 = std.fmt.bytesToHex(sidechain_bundle.dspContractHash().bytes, .lower), .music_gain_db = value.sidechain.music_gain_db, .sidechain_enabled = value.sidechain.sidechain_enabled } else undefined;
    const overlay_run: ?OverlayRun = if (verified) |value| .{ .verified = value, .pcm = overlay_pcm.?, .fact = &overlay_fact, .constant_bpm = if (tempo_sidechain_verified) |v| v.bpm else if (tempo_verified) |v| v.bpm else null, .sidechain = if (fixed_verified) |fixed| .{ .config = .{ .music_gain_db = fixed.sidechain.music_gain_db, .sidechain_enabled = fixed.sidechain.sidechain_enabled }, .fact = &sidechain_fact } else null } else null;
    report.bundle_manifest_sha256 = digest(manifest_bytes);
    report.script_sha256 = digest(script_bytes);
    var bank: ?[]u8 = null;
    const pcm = try a.alloc(f32, @as(usize, max_frames) * 2);
    var host: ?*Host = null;
    defer if (host == null or (host.?.worker_custody_clear and report.session_closed and report.provider_destroyed)) {
        if (host) |value| a.destroy(value);
        if (windows == null) if (bank) |bytes| a.free(bytes);
        a.free(pcm);
    };
    if (args.windows_result) |terminal| terminal.custody = .unknown;
    run(input_bundle, .{ .bank = "", .manifest = manifest_bytes, .policy = policy_bytes, .script = script_bytes, .provenance = provenance_bytes }, &bank, if (windows) |*ctx| ctx.files[0].bytes else null, &report, pcm, &host, overlay_run) catch |err| {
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
    if (args.windows_result) |terminal| {
        terminal.custody = if (host == null) .none else if (host.?.worker_custody_clear and report.session_closed and report.provider_destroyed) .closed else .unknown;
        if (terminal.custody == .unknown) {
            // Never read or publish potentially live Worker-owned artifacts.
            terminal.runtime = .failed;
            terminal.publication.reason = "RuntimeCustodyUnknown";
            return .{ .passed = false, .error_name = report.error_name orelse "RuntimeCustodyUnknown", .cleanup_error = report.cleanup_error, .custody_closed = false };
        }
    }
    const rendered = pcm[0..@as(usize, @intCast(report.rendered_frames * 2))];
    report.metrics = analyze(rendered);
    report.warnings = .{ .silent_or_low_rms = report.metrics.rms < 0.00001, .clipped_samples = report.metrics.clipped_samples != 0 };
    if (!report.metrics.finite and report.error_name == null) report.error_name = "PcmQualityFailed";
    const passed = report.error_name == null and report.cleanup_error == null and report.same_bank and report.same_session and report.expected_action_count >= 2 and
        report.request_accepted == report.expected_action_count and report.request_terminal == report.expected_action_count and report.script_actions_completed == report.expected_action_count and report.stages.len == report.route_state_count and report.transitions.len == report.route_edge_count and report.peak_music_instances <= (if (overlay_mode) @as(u32, 9) else @as(u32, 8)) and report.peak_stream_windows <= 8 and
        report.worker_started and report.worker_joined and report.session_closed and report.provider_destroyed and report.shutdown_resources_observed and report.host_completion_observation_complete and report.shutdown_sample_leases == 0 and report.shutdown_live_instances == 0 and report.host_completion_dropped == 0 and
        (!overlay_mode or (overlay_fact.submitted_frame != null and overlay_fact.effective_frame != null and overlay_fact.terminal_reason != null and overlay_fact.acknowledged and overlay_fact.preparation_failure == null)) and
        (!sidechain_mode or (sidechain_fact.installed != null and sidechain_fact.retired != null and sidechain_fact.retired.?.retirement_frame != null and sidechain_fact.retired.?.reserved_bytes == 0));
    report.result = if (passed) "passed" else "failed";
    if (args.windows_result) |terminal| terminal.runtime = if (passed) .passed else .failed;
    report.requested_allocator_peak_before_artifact_bytes = budget.peak.load(.acquire);
    var artifacts: [11]Artifact = undefined;
    var artifact_count: usize = 0;
    var written: usize = 0;
    var retained_wav: ?[]u8 = null;
    defer if (retained_wav) |bytes| a.free(bytes);
    // Private Windows failed output is clearly diagnostic. No usable WAV
    // name or report.output_sha256 may advertise unsuccessful playback.
    if (report.metrics.finite and (windows == null or passed or report.rendered_frames != 0)) {
        const bytes_for_wav = if (windows != null) @as(usize, @intCast(report.rendered_frames)) * 4 + 128 else @as(usize, max_frames) * 4 + 128;
        const buffer = try a.alloc(u8, bytes_for_wav);
        defer if (windows == null) a.free(buffer);
        if (windows != null) retained_wav = buffer;
        var writer = std.Io.Writer.fixed(buffer);
        try audio.device.writeWavHeader(&writer, @intCast(report.rendered_frames), 48000, audio.device.channel_layout.stereo);
        try audio.device.writeWavSamples(&writer, rendered);
        artifacts[artifact_count] = try sink.write(if (windows != null and !passed) "diagnostic.wav" else "output.wav", writer.buffered(), &written);
        if (windows == null or passed) report.output_sha256 = artifacts[artifact_count].sha256;
        artifact_count += 1;
    }
    for ([_][]const u8{ "script.json", "bundle-manifest.json", "scene-policy.json", "preview-provenance.json" }, [_][]const u8{ script_bytes, manifest_bytes, policy_bytes, provenance_bytes }) |name, bytes| {
        artifacts[artifact_count] = try sink.write(name, bytes, &written);
        artifact_count += 1;
    }
    if (overlay_mode) for ([_][]const u8{ "envelope.json", "project.toml", "overlay.json", "overlay.wav" }, [_][]const u8{ envelope_bytes.?, project_bytes.?, definition_bytes.?, audio_bytes.? }) |name, bytes| {
        artifacts[artifact_count] = try sink.write(name, bytes, &written);
        artifact_count += 1;
    };
    if (sidechain_bytes) |bytes| {
        artifacts[artifact_count] = try sink.write("sidechain.json", bytes, &written);
        artifact_count += 1;
    }
    const report_bytes = if (constant_sidechain_mode) try boundedJson(.{ .schema = "bugu.sme.scene-constant-tempo-stinger-sidechain-report/v1", .profile = tempo_sidechain_bundle.profile, .bpm = tempo_sidechain_verified.?.bpm, .runtime_config = .{ .kind = @tagName(configuration.kind), .quantum_frames = configuration.quantum_frames, .min_plan_lead_frames = rt.scheduler.default_profile.min_plan_lead_frames, .late_race_budget_frames = rt.scheduler.default_profile.late_race_budget_frames }, .qualification = "runtime_execution_only", .pcm_qualified = false, .scene = report, .overlay = overlay_fact, .sidechain = sidechain_fact }, max_report_bytes) else if (sidechain_mode) try boundedJson(.{ .schema = "bugu.sme.scene-sidechain-report/v1", .qualification = "runtime_execution_only", .pcm_qualified = false, .scene = report, .overlay = overlay_fact, .sidechain = sidechain_fact }, max_report_bytes) else if (overlay_mode) try boundedJson(.{ .schema = if (constant_overlay_mode) "bugu.sme.scene-constant-tempo-stinger-report/v1" else "bugu.sme.scene-stinger-report/v1", .scene = report, .overlay = overlay_fact }, max_report_bytes) else try boundedJson(report, max_report_bytes);
    defer a.free(report_bytes);
    artifacts[artifact_count] = try sink.write("report.json", report_bytes, &written);
    artifact_count += 1;
    const manifest = try boundedJson(.{ .schema = if (constant_sidechain_mode) "bugu.sme.scene-constant-tempo-stinger-sidechain-artifacts/v1" else if (sidechain_mode) "bugu.sme.scene-sidechain-artifacts/v1" else if (constant_overlay_mode) "bugu.sme.scene-constant-tempo-stinger-artifacts/v1" else if (overlay_mode) "bugu.sme.scene-stinger-artifacts/v1" else "bugu.sme.scene-project-artifacts/v3", .result = report.result, .files = artifacts[0..artifact_count], .listed_bytes = written, .output_budget_bytes = max_output_bytes, .self_hash_excluded = true }, 65536);
    defer a.free(manifest);
    _ = try sink.write("artifacts.json", manifest, &written);
    if (comptime builtin.os.tag == .windows) if (windows) |*ctx| {
        const terminal = args.windows_result.?;
        try ctx.verify();
        terminal.publication_attempted = true;
        terminal.publication = windows_writer.publishValidated(a, io, ctx.policy, ctx.destination.handle(), ctx.leaf, .{ .directories = &.{}, .files = sink.files[0..sink.count] }, args.windows_fault, .{ .context = ctx, .check = WindowsRun.validate });
    };
    return .{ .passed = passed, .error_name = report.error_name, .cleanup_error = report.cleanup_error, .custody_closed = report.worker_joined and report.session_closed and report.provider_destroyed };
}
fn executeAuthoredWithBudget(init: std.process.Init, args: Args, budget: *Budget) !Outcome {
    if (args.hold_loop_boundary) return error.UnsupportedCapability;
    io = init.io;
    a = budget.allocator();
    const root = try openInputBundle(args.bundle_dir);
    defer root.close(io);
    const manifest = try readInputAt(root, "manifest.json", authored_bundle.max_manifest_bytes);
    defer a.free(manifest);
    var parsed_manifest = try authored_bundle.parseManifest(a, manifest);
    defer parsed_manifest.deinit();
    const m = parsed_manifest.value;
    var iterator = root.iterate();
    var names: [10][64]u8 = undefined;
    var actual: [10][]const u8 = undefined;
    var count: usize = 0;
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .file or count == actual.len) return error.InvalidAuthoredInventory;
        actual[count] = try std.fmt.bufPrint(&names[count], "{s}", .{entry.name});
        count += 1;
    }
    try authored_bundle.verifyInventory(actual[0..count], m.overlay != null, m.sidechain != null);
    const project_bytes = try readInputAt(root, "project.toml", 64 * 1024);
    defer a.free(project_bytes);
    const policy = try readInputAt(root, "authored-policy.json", 4096);
    defer a.free(policy);
    const bank = try readInputAt(root, "bank.smebank", max_bank_bytes);
    var bank_owned = true;
    defer if (bank_owned) a.free(bank);
    const timing = try readInputAt(root, "timing.json", authored_bundle.max_timing_bytes);
    defer a.free(timing);
    const script = try readInputAt(root, "scene-script.json", max_script_bytes);
    defer a.free(script);
    const provenance = try readInputAt(root, "source-provenance.json", 16 * 1024);
    defer a.free(provenance);
    const definition = if (m.overlay != null) try readInputAt(root, "overlay.json", overlay_bundle.overlay.max_document_bytes) else null;
    defer if (definition) |bytes| a.free(bytes);
    const wav = if (m.audio != null) try readInputAt(root, "overlay.wav", overlay_bundle.max_audio_bytes) else null;
    defer if (wav) |bytes| a.free(bytes);
    const sidechain = if (m.sidechain != null) try readInputAt(root, "sidechain.json", sidechain_bundle.max_sidechain_bytes) else null;
    defer if (sidechain) |bytes| a.free(bytes);
    const verified = try authored_bundle.verify(a, .{ .manifest = manifest, .project = project_bytes, .policy = policy, .bank = bank, .timing = timing, .script = script, .provenance = provenance, .overlay = definition, .audio = wav, .sidechain = sidechain });
    const witness = try authored_bundle.witnessBytes(a, bank, project_bytes, timing);
    defer a.free(witness);
    if (witness.len > 2 * 1024 * 1024) return error.ResourceLimitExceeded;
    const output = try createOutputDir(args.output, root);
    defer output.close(io);
    var report: Report = .{ .schema = "bugu.sme.authored-scene-execution/v1", .oracle_scope = "real authored timing execution; separate source-derived full-tick and mixed PCM oracle required", .bundle_manifest_sha256 = digest(manifest), .script_sha256 = digest(script), .bank_sha256 = digest(bank) };
    const resolved = verified.resolved;
    report.content_metadata_observed = true;
    report.initial_state_id = resolved.graph.initial_state_id;
    report.state_count = resolved.graph.state_count;
    report.edge_count = resolved.graph.edge_count;
    report.route_state_count = resolved.route.state_count;
    report.route_edge_count = resolved.route.edge_count;
    report.expected_action_count = resolved.script.count;
    report.content_sha256 = resolved.content_sha256;
    report.platform_profile_sha256 = resolved.platform_profile_sha256;
    const overlay_pcm = if (verified.overlay_definition) |value| try overlay_bundle.overlay.decode(a, &value, wav.?) else null;
    defer if (overlay_pcm) |samples| a.free(samples);
    var overlay_fact: OverlayFact = .{};
    if (verified.overlay_definition) |value| overlay_fact = .{ .envelope_sha256 = digest(manifest), .definition_sha256 = digest(definition.?), .audio_sha256 = digest(wav.?), .event_id = value.stinger_id, .sync = @tagName(value.sync), .requested_frame = 65536 };
    var sidechain_fact: SidechainFact = if (verified.sidechain_definition) |value| .{ .definition_sha256 = digest(sidechain.?), .dsp_contract_sha256 = std.fmt.bytesToHex(sidechain_bundle.dspContractHash().bytes, .lower), .music_gain_db = value.music_gain_db, .sidechain_enabled = value.sidechain_enabled } else undefined;
    const overlay_run: ?OverlayRun = if (verified.overlay_definition) |value| .{ .verified = .{ .definition = value, .trigger_at_frame = 65536 }, .pcm = overlay_pcm.?, .fact = &overlay_fact, .sidechain = if (verified.sidechain_definition) |fixed| .{ .config = .{ .music_gain_db = fixed.music_gain_db, .sidechain_enabled = fixed.sidechain_enabled }, .fact = &sidechain_fact } else null } else null;
    const pcm = try a.alloc(f32, @as(usize, max_frames) * 2);
    var host: ?*Host = null;
    defer if (host == null or (host.?.worker_custody_clear and report.session_closed and report.provider_destroyed)) {
        if (host) |value| a.destroy(value);
        a.free(pcm);
    } else {
        bank_owned = false;
    };
    runAuthored(bank, resolved, &report, pcm, &host, overlay_run, try authored_bundle.validation.Policy.parse(a, policy)) catch |err| {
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
        value.authored_lifecycle.final_render_frame = report.rendered_frames;
        if (value.authored_lifecycle.before_requests[3]) |observed| {
            if (report.rendered_frames >= observed.frame) {
                const bound = std.math.add(u64, observed.cursor, report.rendered_frames - observed.frame) catch return error.ResourceLimitExceeded;
                value.authored_lifecycle.post_stop_cursor_upper_bound = bound;
                value.authored_lifecycle.no_first_loop_seam = observed.loop_epoch == 0 and bound < resolved.authored_timing.?.loop_frames;
            }
        }
        if (!value.authored_lifecycle.no_first_loop_seam and report.error_name == null) report.error_name = "AuthoredNoSeamNotProven";
        if (overlay_run != null and value.authored_lifecycle.overlay_first_prepare == null and report.error_name == null) report.error_name = "AuthoredOverlayPrepareNotObserved";
    }
    const rendered = pcm[0..@as(usize, @intCast(report.rendered_frames * 2))];
    report.metrics = analyze(rendered);
    report.warnings = .{ .silent_or_low_rms = report.metrics.rms < 0.00001, .clipped_samples = report.metrics.clipped_samples != 0 };
    if (!report.metrics.finite and report.error_name == null) report.error_name = "PcmQualityFailed";
    const passed = report.error_name == null and report.cleanup_error == null and report.same_bank and report.same_session and report.expected_action_count == 4 and report.request_accepted == 4 and report.request_terminal == 4 and report.script_actions_completed == 4 and report.stages.len == 3 and report.transitions.len == 2 and report.peak_music_instances <= (if (overlay_run != null) @as(u32, 9) else @as(u32, 8)) and report.peak_stream_windows <= 8 and report.worker_started and report.worker_joined and report.session_closed and report.provider_destroyed and report.shutdown_resources_observed and report.host_completion_observation_complete and report.shutdown_sample_leases == 0 and report.shutdown_live_instances == 0 and report.host_completion_dropped == 0 and
        (overlay_run == null or (overlay_fact.submitted_frame != null and overlay_fact.effective_frame != null and overlay_fact.terminal_reason != null and overlay_fact.acknowledged and overlay_fact.preparation_failure == null)) and
        (verified.sidechain_definition == null or (sidechain_fact.installed != null and sidechain_fact.retired != null and sidechain_fact.retired.?.retirement_frame != null and sidechain_fact.retired.?.reserved_bytes == 0));
    report.result = if (passed) "passed" else "failed";
    report.requested_allocator_peak_before_artifact_bytes = budget.peak.load(.acquire);
    var artifacts: [12]Artifact = undefined;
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
    for ([_][]const u8{ "bundle-manifest.json", "project.toml", "authored-policy.json", "timing.json", "scene-script.json", "source-provenance.json", "timing-witness.json" }, [_][]const u8{ manifest, project_bytes, policy, timing, script, provenance, witness }) |name, bytes| {
        artifacts[artifact_count] = try writeFresh(output, name, bytes, &written);
        artifact_count += 1;
    }
    if (definition) |bytes| {
        artifacts[artifact_count] = try writeFresh(output, "overlay.json", bytes, &written);
        artifact_count += 1;
    }
    if (wav) |bytes| {
        artifacts[artifact_count] = try writeFresh(output, "overlay.wav", bytes, &written);
        artifact_count += 1;
    }
    if (sidechain) |bytes| {
        artifacts[artifact_count] = try writeFresh(output, "sidechain.json", bytes, &written);
        artifact_count += 1;
    }
    const report_bytes = try boundedJson(.{ .schema = "bugu.sme.authored-scene-report/v1", .profile = authored_bundle.profile, .source_sha256 = digest(project_bytes), .timing_sha256 = digest(timing), .runtime_config = .{ .kind = @tagName(configuration.kind), .quantum_frames = configuration.quantum_frames, .min_plan_lead_frames = rt.scheduler.default_profile.min_plan_lead_frames, .late_race_budget_frames = rt.scheduler.default_profile.late_race_budget_frames }, .qualification = "runtime_execution_only", .pcm_qualified = false, .authored_lifecycle = if (host) |value| value.authored_lifecycle else null, .scene = report, .overlay = if (overlay_run != null) overlay_fact else null, .sidechain = if (verified.sidechain_definition != null) sidechain_fact else null }, max_report_bytes);
    defer a.free(report_bytes);
    artifacts[artifact_count] = try writeFresh(output, "report.json", report_bytes, &written);
    artifact_count += 1;
    const artifact_manifest = try boundedJson(.{ .schema = "bugu.sme.authored-scene-artifacts/v1", .result = report.result, .files = artifacts[0..artifact_count], .listed_bytes = written, .output_budget_bytes = max_output_bytes, .self_hash_excluded = true }, 65536);
    defer a.free(artifact_manifest);
    _ = try writeFresh(output, "artifacts.json", artifact_manifest, &written);
    return .{ .passed = passed, .error_name = report.error_name, .cleanup_error = report.cleanup_error, .custody_closed = report.worker_joined and report.session_closed and report.provider_destroyed };
}
fn runAuthored(bank: []const u8, resolved: bundle.Resolved, report: *Report, pcm: []f32, host_out: *?*Host, overlay: ?OverlayRun, authored_config: Session.AuthoredTimingConfigV1) !void {
    const host = try Host.create(bank, resolved, report, pcm, overlay, authored_config);
    host_out.* = host;
    // Report slices refer to the actual heap-lived owner, never stack temporaries.
    for (host.resolved.graph.states(), 0..) |state, i| {
        host.state_ids[i] = state.id;
        host.segment_ids[i] = state.segment_id;
    }
    report.resolved_state_ids = host.state_ids[0..resolved.graph.state_count];
    report.resolved_segment_ids = host.segment_ids[0..resolved.graph.state_count];
    report.resolved_transition_ids = host.resolved.transition_ids[0..resolved.graph.edge_count];
    report.route_state_ids = host.resolved.route.states();
    report.route_edge_ids = host.resolved.route.edges();
    report.resolved_sources = &host.resolved.sources;
    try host.worker.start();
    report.worker_started = true;
    try host.load(bank);
    try host.play(try Program.fromResolved(&host.resolved));
}

fn run(input_bundle: std.Io.Dir, input: bundle.Inputs, bank: *?[]u8, captured_bank: ?[]u8, report: *Report, pcm: []f32, host_out: *?*Host, overlay: ?OverlayRun) !void {
    bank.* = if (captured_bank) |bytes| bytes else try readInputAt(input_bundle, bundle.bank_filename, max_bank_bytes);
    if (captured_bank == null) try validateBundleInventory(input_bundle);
    report.bank_sha256 = digest(bank.*.?);
    var diagnostic: bundle.Diagnostic = .{};
    var files = input;
    files.bank = bank.*.?;
    var resolved = bundle.inspectVerified(a, files, &diagnostic) catch |err| {
        report.bundle_validation = diagnostic;
        return err;
    };
    report.constant_tempo = resolved.constant_tempo;
    report.fixed_meter = resolved.fixed_meter;
    if (report.held_loop_boundary) {
        const tempo = resolved.constant_tempo orelse return error.ConstantTempoProfileRequired;
        resolved.route = try resolved.graph.route(&.{resolved.graph.initial_state_id}, null);
        // A distinct, bounded verification program, never a replacement authority
        // for the already authenticated source script. Keep > one quantum on both
        // sides of the real media loop even with the permitted start deadline.
        const stop_at = ((tempo.loop_frames + quantum - 1) / quantum) * quantum + 49152;
        resolved.script = .{ .count = 2 };
        resolved.script.storage[0] = .{ .action_id = 1, .at_frame = 0, .deadline_frame = 16384, .action = .start, .state_id = resolved.graph.initial_state_id };
        resolved.script.storage[1] = .{ .action_id = 2, .at_frame = stop_at, .deadline_frame = stop_at + 50944, .action = .stop };
    }
    report.content_metadata_observed = true;
    report.initial_state_id = resolved.graph.initial_state_id;
    report.state_count = resolved.graph.state_count;
    report.edge_count = resolved.graph.edge_count;
    report.route_state_count = resolved.route.state_count;
    report.route_edge_count = resolved.route.edge_count;
    report.expected_action_count = resolved.script.count;
    report.content_sha256 = resolved.content_sha256;
    report.platform_profile_sha256 = resolved.platform_profile_sha256;
    if (overlay) |value| {
        if (value.constant_bpm) |bpm| {
            if (resolved.constant_tempo == null or resolved.constant_tempo.?.bpm != bpm or resolved.cue_exit_timing) return error.OverlayTempoMismatch;
        } else if (resolved.constant_tempo != null) return error.UnsupportedOverlayProfile;
        const actions = resolved.script.actions();
        if (value.verified.trigger_at_frame <= actions[0].at_frame or value.verified.trigger_at_frame >= actions[actions.len - 1].at_frame) return error.OverlayTriggerOutsidePlayback;
        report.oracle_scope = if (value.sidechain != null) "runtime execution only; fixed sidechain plus scene and overlay PCM is not independently qualified; old scene/stinger oracles are inapplicable" else if (value.constant_bpm != null) "mixed constant-tempo V3 scene and resident overlay; separate constant-tempo mixed PCM oracle required" else "mixed fixed-V3 scene and resident overlay; separate overlay facts bind real phases and drain; old scene-only PCM oracle is not applicable";
    }
    const host = try Host.create(bank.*.?, resolved, report, pcm, overlay, null);
    host_out.* = host;
    // Report slices refer to the actual heap-lived owner, never stack temporaries.
    for (host.resolved.graph.states(), 0..) |state, i| {
        host.state_ids[i] = state.id;
        host.segment_ids[i] = state.segment_id;
    }
    report.resolved_state_ids = host.state_ids[0..resolved.graph.state_count];
    report.resolved_segment_ids = host.segment_ids[0..resolved.graph.state_count];
    report.resolved_transition_ids = host.resolved.transition_ids[0..resolved.graph.edge_count];
    report.route_state_ids = host.resolved.route.states();
    report.route_edge_ids = host.resolved.route.edges();
    report.resolved_sources = &host.resolved.sources;
    try host.worker.start();
    report.worker_started = true;
    try host.load(bank.*.?);
    try host.play(try Program.fromResolved(&host.resolved));
    if (report.held_loop_boundary) {
        const stage = host.stages[0];
        const boundary = stage.entry_frame + resolved.constant_tempo.?.loop_frames;
        if (stage.compare_start_frame >= boundary or stage.compare_end_frame <= boundary + 16384) return error.LoopBoundaryNotObserved;
        report.loop_boundary_frame = boundary;
        report.loop_post_boundary_frames = stage.compare_end_frame - boundary;
    }
}

const Ticket = music.MusicRequestTicketV1;
const BankRef = music.MusicBankRefV1;
const Receipt = music.MusicRuntimeReceiptV1;
const Action = struct { action_id: u32, at_frame: u64, deadline_frame: u64, operation: wire.Operation, state: ?music.MusicStateId };
const Program = struct {
    actions: [wire.max_actions]Action = undefined,
    count: usize,
    route: bundle.core.Route,
    fn fromResolved(resolved: *const bundle.Resolved) !Program {
        try resolved.graph.validateBoundRoute(&resolved.route, null);
        var result: Program = .{ .count = resolved.script.count, .route = resolved.route };
        for (resolved.script.actions(), 0..) |item, i| result.actions[i] = .{ .action_id = item.action_id, .at_frame = item.at_frame, .deadline_frame = item.deadline_frame, .operation = item.action, .state = if (item.state_id) |id| @enumFromInt(id) else null };
        try result.validate();
        return result;
    }
    fn validate(self: *const Program) !void {
        if (self.route.state_count == 0 or self.route.state_count > 9 or self.count != self.route.state_count + 1 or self.count > wire.max_actions) return error.InvalidActionCount;
        for (self.actions[0..self.count], 0..) |action, i| {
            if (action.action_id != i + 1 or action.at_frame % quantum != 0 or action.deadline_frame % quantum != 0 or action.at_frame >= action.deadline_frame or action.deadline_frame > max_frames) return error.InvalidActionOrder;
            if (i == self.count - 1) {
                if (action.operation != .stop or action.state != null) return error.InvalidActionOrder;
            } else {
                if (action.state == null or action.state.?.value() != self.route.state_ids[i] or action.operation != (if (i == 0) wire.Operation.start else wire.Operation.state)) return error.InvalidActionOrder;
            }
            if (i == 0 and action.at_frame != 0) return error.InvalidActionOrder;
        }
    }
};
fn identityField(name: []const u8) bool {
    for ([_][]const u8{ "event_id", "request_id", "phase_context", "phase_transport_epoch", "phase_plan_id", "phase_plan_epoch", "phase_id", "phase_asset_generation", "bank_context", "asset_generation", "transport_epoch", "state_id", "initial_state_id", "segment_id", "source_segment", "target_segment", "from_state", "to_state", "edge_id", "sound_id", "layer_id", "resolved_state_ids", "resolved_transition_ids", "resolved_segment_ids", "route_state_ids", "route_edge_ids" }) |key| if (std.mem.eql(u8, name, key)) return true;
    return false;
}
fn safeJson(value: anytype, name: []const u8, j: *std.json.Stringify) anyerror!void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            try j.beginObject();
            inline for (info.fields) |field| {
                try j.objectField(field.name);
                try safeJson(@field(value, field.name), field.name, j);
            }
            try j.endObject();
        },
        .optional => if (value) |v| try safeJson(v, name, j) else try j.write(null),
        .array => |info| {
            if (info.child == u8) {
                try j.write(@as([]const u8, &value));
            } else {
                try j.beginArray();
                for (value) |v| try safeJson(v, name, j);
                try j.endArray();
            }
        },
        .pointer => |info| {
            if (info.size == .slice) {
                if (info.child == u8) {
                    try j.write(value);
                } else {
                    try j.beginArray();
                    for (value) |v| try safeJson(v, name, j);
                    try j.endArray();
                }
            } else try j.write(value);
        },
        .int => {
            if (T == u64 and identityField(name)) {
                var hex: [16]u8 = undefined;
                try j.write(try std.fmt.bufPrint(&hex, "{x:0>16}", .{value}));
            } else try j.write(value);
        },
        else => try j.write(value),
    }
}
pub const Fact = struct {
    action_id: u32 = 0,
    ticket: ?Ticket = null,
    submitted_frame: ?u64 = null,
    accepted_control_tick: ?u64 = null,
    accepted_render_frame: ?u64 = null,
    accepted_observed_frame: ?u64 = null,
    terminal_observed_frame: ?u64 = null,
    effective_frame: ?u64 = null,
    settled_frame: ?u64 = null,
    settled_segment: ?u64 = null,
    settled_source_incarnation: ?u64 = null,
};
pub const Runner = struct {
    pub const Phase = enum { ready, receipts, settlement, stop_drain, complete };
    program: Program,
    bank: BankRef,
    facts: [wire.max_actions]Fact = @splat(.{}),
    cursor: usize = 0,
    phase: Phase = .ready,
    last_observed_frame: u64 = 0,

    pub fn init(program: Program, bank: BankRef) !Runner {
        try program.validate();
        if (bank.context == 0 or bank.asset_generation == 0 or bank.handle.generation == 0) return error.InvalidRunnerInput;
        return .{ .program = program, .bank = bank };
    }
    pub fn isComplete(self: *const Runner) bool {
        return self.phase == .complete;
    }
    pub fn currentAction(self: *const Runner) ?Action {
        if (self.cursor >= self.program.count) return null;
        return self.program.actions[self.cursor];
    }
    fn withinDeadline(self: *const Runner, frame: u64) !void {
        if (frame > max_frames) return error.SceneFrameBudgetExceeded;
        if (frame < self.last_observed_frame) return error.StaleObservation;
        if (self.currentAction()) |action| if (frame > action.deadline_frame) return error.ActionDeadlineExceeded;
    }
    /// Caller may submit only the returned action through the typed public API.
    /// A previous execution receipt alone never advances this cursor.
    pub fn next(self: *const Runner, frame: u64) !?Action {
        try self.withinDeadline(frame);
        if (self.phase != .ready) return null;
        const action = self.currentAction() orelse return error.InvalidRunnerState;
        if (frame < action.at_frame) return null;
        return action;
    }
    /// Bind the actual returned ticket, not a predicted sequence number.
    pub fn submitted(self: *Runner, ticket: Ticket, frame: u64) !void {
        const action = (try self.next(frame)) orelse return error.SubmissionNotReady;
        if (ticket.context != self.bank.context or !std.meta.eql(ticket.bank, self.bank) or ticket.request_id == 0) return error.WrongTicket;
        for (self.facts[0..self.cursor]) |fact| if (fact.ticket) |prior| {
            if (prior.request_id == ticket.request_id) return error.DuplicateTicket;
        };
        self.facts[self.cursor] = .{ .action_id = action.action_id, .ticket = ticket, .submitted_frame = frame };
        self.last_observed_frame = frame;
        self.phase = .receipts;
    }
    pub fn observe(self: *Runner, receipt: Receipt, observed_frame: u64) !void {
        try self.withinDeadline(observed_frame);
        if (self.phase != .receipts) return error.UnexpectedReceipt;
        const fact = &self.facts[self.cursor];
        if (receipt.version != 1 or !std.meta.eql(receipt.ticket, fact.ticket.?)) return error.WrongTicket;
        if (observed_frame < fact.submitted_frame.?) return error.StaleObservation;
        switch (receipt.event) {
            .accepted => |accepted| {
                if (fact.accepted_control_tick != null) return error.DuplicateAcceptedReceipt;
                if (accepted.control_tick == 0 or accepted.render_frame < fact.submitted_frame.? or accepted.render_frame > observed_frame) return error.InvalidReceiptOrder;
                fact.accepted_control_tick = accepted.control_tick;
                fact.accepted_render_frame = accepted.render_frame;
                fact.accepted_observed_frame = observed_frame;
                self.last_observed_frame = observed_frame;
            },
            .terminal => |terminal| {
                if (fact.accepted_control_tick == null) return error.TerminalBeforeAccepted;
                if (terminal != .executed) return error.UnexpectedTerminal;
                const executed = terminal.executed;
                try executed.token.validate();
                if (executed.outcome != .executed or executed.token.context.value() != self.bank.context or executed.token.asset_generation.value() != self.bank.asset_generation) return error.WrongPhaseIdentity;
                if (executed.effective_frame < fact.accepted_render_frame.? or executed.effective_frame > observed_frame) return error.InvalidReceiptOrder;
                fact.terminal_observed_frame = observed_frame;
                fact.effective_frame = executed.effective_frame;
                self.last_observed_frame = observed_frame;
                self.phase = if (self.program.actions[self.cursor].operation == .stop) .stop_drain else .settlement;
            },
        }
    }
    /// Pass the actual owner.sceneProgress observation. It is deliberately not
    /// persisted as a reusable permission for a later production submission.
    /// Expected segment and windows come from the independently projected bank.
    pub fn settledV3(self: *Runner, progress: anytype, expected_window_count: u32, expected_segment: u64) !bool {
        if (expected_window_count < 1 or expected_window_count > 4) return error.WrongSettledScene;
        try self.withinDeadline(progress.render_frame);
        if (self.phase != .settlement) return error.SettlementNotExpected;
        const fact = &self.facts[self.cursor];
        if (progress.render_frame < fact.terminal_observed_frame.?) return error.StaleObservation;
        if (!progress.settled) {
            self.last_observed_frame = progress.render_frame;
            return false;
        }
        const action = self.program.actions[self.cursor];
        if (progress.state != action.state.? or progress.segment != expected_segment or progress.window_count != expected_window_count or progress.source_incarnation == 0) return error.WrongSettledScene;
        if (action.operation == .state and progress.render_frame - fact.effective_frame.? < fade_frames) return error.PrematureSettlement;
        self.last_observed_frame = progress.render_frame;
        fact.settled_frame = progress.render_frame;
        fact.settled_segment = progress.segment;
        fact.settled_source_incarnation = progress.source_incarnation;
        self.cursor += 1;
        self.phase = .ready;
        return true;
    }
    /// The demo supplies the conjunction of its actual shutdown/stop resource
    /// observations. A stop execution receipt does not imply resources drained.
    pub fn drained(self: *Runner, frame: u64, actual_drained: bool) !bool {
        try self.withinDeadline(frame);
        if (self.phase != .stop_drain) return error.StopDrainNotExpected;
        const fact = &self.facts[self.cursor];
        if (frame < fact.terminal_observed_frame.?) return error.StaleObservation;
        if (!actual_drained) {
            self.last_observed_frame = frame;
            return false;
        }
        self.last_observed_frame = frame;
        fact.settled_frame = frame;
        self.cursor += 1;
        if (self.cursor != self.program.count) return error.InvalidRunnerState;
        self.phase = .complete;
        return true;
    }
};

// event_id occurs only in the explicit overlay report. Keep full author IDs
// lossless for JSON consumers whose number type cannot represent all u64s.
test "overlay event identity remains fixed hexadecimal above JSON safe integer range" {
    for ([_]u64{ 0x0020000000000001, 0xffffffffffffffff }, [_][]const u8{ "0020000000000001", "ffffffffffffffff" }) |id, expected| {
        var buffer: [128]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        var stringify: std.json.Stringify = .{ .writer = &writer, .options = .{} };
        try safeJson(.{ .event_id = id, .requested_frame = @as(u64, 256) }, "", &stringify);
        const parsed = try std.json.parseFromSlice(struct { event_id: []const u8, requested_frame: u64 }, std.testing.allocator, writer.buffered(), .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(expected, parsed.value.event_id);
        try std.testing.expectEqual(@as(u64, 256), parsed.value.requested_frame);
        try std.testing.expectEqual(id, try std.fmt.parseInt(u64, parsed.value.event_id, 16));
    }
}

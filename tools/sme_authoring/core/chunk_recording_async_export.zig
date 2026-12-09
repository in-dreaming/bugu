//! One serialized Control/Render producer and one dedicated non-RT disk writer.
//! This does not admit concurrent device callbacks or change recording profiles.
//! Session, Storage, Scratch, Io and the borrowed parent directory must survive
//! actual worker return AND join. No timeout transfers their ownership.
const std = @import("std");
const builtin = @import("builtin");
const trace = @import("sme-trace");
const recording = trace.chunk_recording;
const pcm = trace.chunk_pcm_proof;
const confirmed_sink = @import("sme-author-confirmed-file-sink");
pub const publication = @import("sme-author-publication");
pub const file_name = "recording.smechn";

pub const Limits = struct {
    /// Counts every writeStep, including idle/zero writes, and every poll while
    /// a terminal is accepted but producer handoff is pending. Not a time limit.
    max_steps: u64,
    bytes_per_step: usize,
};
pub const Startup = enum(u8) { pending, ready, failed };
pub const State = enum(u8) { idle, starting, recording, awaiting_producer, finalizing, committing, saved, incomplete };
pub const CancelResult = enum { accepted, already_cancelled, too_late, already_failed };
const Gate = enum(u8) { open, cancelled, failed, committing, published };
var next_session_generation: std.atomic.Value(u64) = .init(1);

/// One-shot capability: an address alone, user-chosen recording ID, old receipt,
/// or reused storage ID cannot address a later session.
pub const Identity = struct {
    session_address: usize,
    session_generation: u64,
    storage_address: usize,
    storage_id: u64,
    incarnation: u64,
    storage_generation: u64,
    recording_id: trace.schema.Hash,
};
pub const Published = struct {
    completion: recording.ExportCompletion,
    file_sync_completed: bool,
    publication_scope: enum { fresh_directory_no_replace } = .fresh_directory_no_replace,
    os_crash_durability_not_attested: void = {},
    runtime_replay_validation_required: void = {},
};
/// Immutable only after worker_finished acquire, and returned only by join.
/// A cleanup error means resources still require investigation; it never grants
/// permission to destroy attached storage or another thread's live resources.
pub const Result = struct {
    identity: Identity,
    failure: ?anyerror = null,
    publication: publication.PublicationStatus = .{},
    accepted: ?recording.ExportCompletion = null,
    file_sync_completed: bool = false,
    published: ?Published = null,
    /// Candidate is exposed only after successful rename. No companion is saved.
    original_pcm: ?pcm.Proof = null,
    cleanup_error: ?anyerror = null,
    write_error: ?anyerror = null,
    steps_used: u64 = 0,
    confirmed_file_bytes: u64 = 0,
};
/// Individually atomic fields, not a coherent multiword cut. Incomplete does
/// not mean worker_finished: a blocked write still owns every borrowed resource.
pub const Snapshot = struct {
    state: State,
    startup: Startup,
    producer_handed_off: bool,
    worker_finished: bool,
    joined: bool,
    steps_used: u64,
    confirmed_file_bytes: u64,
    terminal_accepted: bool,
    cancel_requested: bool,
};

pub const Event = enum { before_setup, ready, before_write, terminal_accepted, before_sync, after_sync, before_commit, commit_entered };
pub const WriteAction = confirmed_sink.WriteAction;
/// Fault/barrier seam, accepted ONLY in Zig test builds. No hook receives a
/// receipt, exporter, file handle, scratch or sink; it cannot fabricate success.
/// Physical writes, stat, sync and no-replace rename remain the real operations.
pub const TestingHooks = struct {
    context: *anyopaque,
    on_event: ?*const fn (*anyopaque, Event) anyerror!void = null,
    before_write: ?*const fn (*anyopaque, u64, usize) WriteAction = null,
};
pub const Options = struct {
    limits: Limits,
    idle_sleep_ns: u64 = 1_000_000,
    testing_hooks: ?*TestingHooks = null,
};

/// Address-stable, one-shot host lifecycle. All producer methods are serialized
/// on the existing Control owner, outside Render. cancel/status may be polled
/// concurrently; start and join require host exclusion from other lifecycle
/// calls. No method invokes or repeats an engine command or changes Invocation.
///
/// Call start immediately after the REAL beginChunkRecordingV1 invocation;
/// exclude producer mutations until waitReady/startup resolves. Continue the
/// existing bounded max_inputs and real tick/Render/ticket cleanup. At stop,
/// call the REAL endChunkRecordingV1 and preserve its .started engine result.
/// Then reconcile and explicitly hand off only after producer mutation ends.
/// An already-failed recording still needs real runtime cleanup and handoff.
pub const Session = struct {
    bound_address: usize = 0,
    identity: Identity = undefined,
    io: std.Io = undefined,
    parent: std.Io.Dir = undefined,
    name: [255]u8 = undefined,
    name_len: usize = 0,
    storage: *recording.Storage = undefined,
    scratch: *recording.Scratch = undefined,
    options: Options = undefined,
    thread: ?std.Thread = null,
    exporter: ?recording.Exporter = null,
    result: Result = undefined,
    original_pcm_capture: ?*pcm.Capture = null,
    original_pcm_candidate: ?pcm.Proof = null,
    state_value: std.atomic.Value(State) = .init(.idle),
    startup_value: std.atomic.Value(Startup) = .init(.pending),
    gate: std.atomic.Value(Gate) = .init(.open),
    handed_off: std.atomic.Value(bool) = .init(false),
    worker_finished: std.atomic.Value(bool) = .init(false),
    joined: std.atomic.Value(bool) = .init(false),
    steps_used: std.atomic.Value(u64) = .init(0),
    confirmed_file_bytes: std.atomic.Value(u64) = .init(0),
    terminal_accepted: std.atomic.Value(bool) = .init(false),

    /// Fixed setup outside audio. Once accepted, ALL startup failures (including
    /// spawn failure) retain an Identity; waitReady reports the error and the
    /// caller must hand off and join. Preflight rejection cannot hide a worker.
    /// Exporter construction occurs under setup exclusion; spawning transfers
    /// its exclusive ownership to the writer before its first bound method.
    pub fn start(self: *Session, io: std.Io, parent: std.Io.Dir, name: []const u8, storage: *recording.Storage, scratch: *recording.Scratch, options: Options) !Identity {
        if (self.bound_address != 0 or self.state_value.load(.acquire) != .idle) return error.AlreadyStarted;
        if (storage.bound_address != @intFromPtr(storage) or storage.storage_generation == 0) return error.InvalidIdentity;
        if (storage.status().state != .active or storage.closed.load(.acquire)) return error.InvalidState;
        if (storage.exporter_ever_attached or storage.exporter_attached.load(.acquire)) return error.InUse;
        try storage.preamble.validate();
        const generation = next_session_generation.load(.monotonic);
        if (generation == std.math.maxInt(u64)) return error.IdentityExhausted;
        if (next_session_generation.cmpxchgStrong(generation, generation + 1, .monotonic, .monotonic) != null) return error.Busy;
        self.bound_address = @intFromPtr(self);
        self.identity = .{
            .session_address = self.bound_address,
            .session_generation = generation,
            .storage_address = @intFromPtr(storage),
            .storage_id = storage.storage_id,
            .incarnation = storage.incarnation,
            .storage_generation = storage.storage_generation,
            .recording_id = storage.preamble.recording_id,
        };
        self.io = io;
        self.parent = parent;
        self.storage = storage;
        self.scratch = scratch;
        self.options = options;
        self.result = .{ .identity = self.identity };
        self.state_value.store(.starting, .release);
        self.exporter = recording.Exporter.init(storage, scratch) catch |err| {
            self.failWithoutWorker(err);
            return self.identity;
        };
        if (options.limits.max_steps == 0 or options.limits.bytes_per_step == 0 or options.idle_sleep_ns > std.time.ns_per_s) {
            self.failWithoutWorker(error.InvalidLimits);
            return self.identity;
        }
        if (!builtin.is_test and options.testing_hooks != null) {
            self.failWithoutWorker(error.TestHooksUnavailable);
            return self.identity;
        }
        if (name.len > self.name.len) {
            self.failWithoutWorker(error.NameTooLong);
            return self.identity;
        }
        @memcpy(self.name[0..name.len], name);
        self.name_len = name.len;
        self.thread = std.Thread.spawn(.{ .stack_size = 512 * 1024 }, workerMain, .{self}) catch |err| {
            self.failWithoutWorker(err);
            return self.identity;
        };
        return self.identity;
    }

    pub fn startup(self: *const Session, identity: Identity) !Startup {
        try self.checkIdentity(identity);
        return self.startup_value.load(.acquire);
    }
    /// Explicitly blocking HOST-only wait; no timeout or teardown side effect.
    pub fn waitReady(self: *const Session, identity: Identity) !void {
        while (true) switch (try self.startup(identity)) {
            .pending => std.Thread.yield() catch {},
            .ready => return,
            .failed => return error.StartupFailed,
        };
    }

    /// Producer-only; call between the existing serialized capture operations.
    /// In particular reconcile an accepted host cancel before further recording.
    /// Never call after handoff, even if the saved result is still pending.
    pub fn producerService(self: *Session, identity: Identity) !recording.Status {
        try self.checkIdentity(identity);
        if (self.handed_off.load(.acquire)) return error.ProducerAlreadyHandedOff;
        if (self.startup_value.load(.acquire) == .pending) return error.StartupPending;
        const gate = self.gate.load(.acquire);
        if (gate == .cancelled or gate == .failed) self.storage.fail(.export_failed, self.storage.frontier);
        self.storage.serviceFailure();
        return self.storage.status();
    }

    /// This is a trusted ownership promise, NOT a caller-supplied completion.
    /// Requires actual closed storage, normally following real owner.end... .
    /// Stop every producer mutation, Capture append and owner recording access
    /// before this call. Ownership of optional Capture passes by release/acquire.
    /// The producer alone hashes original PCM offline, never on a device callback.
    pub fn handoffProducerClosed(self: *Session, identity: Identity, capture: ?*pcm.Capture) !void {
        try self.checkIdentity(identity);
        if (self.handed_off.load(.acquire)) return error.ProducerAlreadyHandedOff;
        _ = try self.producerService(identity);
        if (!self.storage.closed.load(.acquire)) return error.ProducerNotClosed;
        if (capture) |value| {
            if (value.storage != self.storage or value.storage_id != identity.storage_id or value.incarnation != identity.incarnation or
                value.storage_generation != identity.storage_generation or !std.meta.eql(value.preamble, self.storage.preamble)) return error.ProofBindingMismatch;
        }
        self.original_pcm_capture = capture;
        // A failed spawn has no worker to consume the transferred accumulator.
        if (self.thread == null) if (capture) |value| value.fail();
        self.handed_off.store(true, .release);
    }

    /// Host-only linearization: open -> cancelled wins before open -> committing.
    /// Too late includes rename pending, even if rename subsequently fails. It
    /// never claims publication succeeded; only a joined .published value does.
    pub fn cancel(self: *Session, identity: Identity) !CancelResult {
        try self.checkIdentity(identity);
        const old = self.gate.cmpxchgStrong(.open, .cancelled, .acq_rel, .acquire) orelse return .accepted;
        return switch (old) {
            .cancelled => .already_cancelled,
            .failed => .already_failed,
            .committing, .published => .too_late,
            .open => unreachable,
        };
    }

    pub fn status(self: *const Session, identity: Identity) !Snapshot {
        try self.checkIdentity(identity);
        const gate = self.gate.load(.acquire);
        return .{
            .state = if (gate == .cancelled) .incomplete else self.state_value.load(.acquire),
            .startup = self.startup_value.load(.acquire),
            .producer_handed_off = self.handed_off.load(.acquire),
            .worker_finished = self.worker_finished.load(.acquire),
            .joined = self.joined.load(.acquire),
            .steps_used = self.steps_used.load(.acquire),
            .confirmed_file_bytes = self.confirmed_file_bytes.load(.acquire),
            .terminal_accepted = self.terminal_accepted.load(.acquire),
            .cancel_requested = gate == .cancelled,
        };
    }

    /// Never joins a live worker. null retains ALL ownership, including when a
    /// write/sync is blocked or cancellation has already been accepted. The
    /// actual join occurs only after the worker publishes its return boundary.
    /// Serialize joins; stale/double consumers cannot obtain another result.
    pub fn tryJoin(self: *Session, identity: Identity) !?Result {
        try self.checkIdentity(identity);
        if (self.joined.load(.acquire)) return error.AlreadyJoined;
        if (!self.handed_off.load(.acquire)) return error.ProducerHandoffRequired;
        if (!self.worker_finished.load(.acquire)) return null;
        if (self.joined.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return error.AlreadyJoined;
        if (self.thread) |thread| thread.join();
        self.thread = null;
        return self.result;
    }
    pub fn waitJoin(self: *Session, identity: Identity) !Result {
        while (true) {
            if (try self.tryJoin(identity)) |result| return result;
            std.Thread.yield() catch {};
        }
    }

    fn checkIdentity(self: *const Session, identity: Identity) !void {
        if (self.bound_address == 0 or self.bound_address != @intFromPtr(self) or !std.meta.eql(identity, self.identity)) return error.StaleSession;
    }
    fn event(self: *Session, value: Event) !void {
        if (builtin.is_test) if (self.options.testing_hooks) |hooks| if (hooks.on_event) |callback| try callback(hooks.context, value);
    }
    fn pause(self: *Session) void {
        if (self.options.idle_sleep_ns == 0) {
            std.Thread.yield() catch {};
        } else std.Io.sleep(self.io, .fromNanoseconds(@intCast(self.options.idle_sleep_ns)), .awake) catch {};
    }
    fn checkAbort(self: *Session) !void {
        if (self.gate.load(.acquire) == .cancelled) return error.Cancelled;
        if (self.storage.status().reason != .none) return error.ExportFailed;
    }
    fn chargeStep(self: *Session) !void {
        if (self.result.steps_used == self.options.limits.max_steps) return error.ExportWorkLimit;
        self.result.steps_used += 1;
        self.steps_used.store(self.result.steps_used, .release);
    }
    fn failWithoutWorker(self: *Session, err: anyerror) void {
        self.result.failure = err;
        self.gate.store(.failed, .release);
        // Setup still exclusively owns the producer and no thread exists.
        self.storage.fail(.export_failed, self.storage.frontier);
        if (self.exporter) |*exporter| {
            exporter.abandonArtifact() catch |cleanup_err| {
                self.result.cleanup_error = cleanup_err;
            };
            exporter.discardRemaining() catch |cleanup_err| {
                self.result.cleanup_error = cleanup_err;
            };
            exporter.deinit() catch |cleanup_err| {
                self.result.cleanup_error = cleanup_err;
            };
        } else self.result.cleanup_error = err;
        self.state_value.store(.incomplete, .release);
        self.startup_value.store(.failed, .release);
        self.worker_finished.store(true, .release);
    }
    fn failOnWriter(self: *Session, err: anyerror) void {
        self.result.failure = err;
        // Preserve accepted cancellation as the irreversible gate winner.
        _ = self.gate.cmpxchgStrong(.open, .failed, .acq_rel, .acquire);
        // A claimed commit stays too late for cancellation even when rename
        // subsequently fails. State/result report that failure independently.
        self.exporter.?.abandonArtifact() catch |cleanup_err| {
            self.result.cleanup_error = cleanup_err;
        };
        self.state_value.store(.incomplete, .release);
        _ = self.startup_value.cmpxchgStrong(.pending, .failed, .release, .monotonic);
    }
    fn waitHandoff(self: *Session) void {
        // Failure is already permanent. This is solely lifetime retention, not
        // extra export work or a new queue; only the producer can relinquish it.
        while (!self.handed_off.load(.acquire)) self.pause();
    }
    fn workerMain(self: *Session) void {
        publication.publish(self.io, self.parent, self.name[0..self.name_len], .{ .context = self, .write = writePayload }, .none, &self.result.publication) catch |err| {
            if (self.result.failure == null) self.failOnWriter(err);
            self.waitHandoff();
            if (self.original_pcm_capture) |capture| capture.fail();
            self.exporter.?.discardRemaining() catch |cleanup_err| {
                self.result.cleanup_error = cleanup_err;
            };
            self.exporter.?.deinit() catch |cleanup_err| {
                self.result.cleanup_error = cleanup_err;
            };
            self.worker_finished.store(true, .release);
            return;
        };
        // Rename actually succeeded. No later cleanup error revokes that fact.
        self.result.published = .{ .completion = self.result.accepted.?, .file_sync_completed = self.result.file_sync_completed };
        self.result.original_pcm = self.original_pcm_candidate;
        self.gate.store(.published, .release);
        self.exporter.?.deinit() catch |cleanup_err| {
            self.result.cleanup_error = cleanup_err;
        };
        self.state_value.store(.saved, .release);
        self.worker_finished.store(true, .release);
    }

    fn writePayload(context: *anyopaque, io: std.Io, root: std.Io.Dir) !void {
        const self: *Session = @ptrCast(@alignCast(context));
        // Signal failure before fresh_directory performs potentially slow
        // private-payload cleanup. Only this worker touches the exporter.
        errdefer |err| self.failOnWriter(err);
        try self.event(.before_setup);
        try self.checkAbort();
        const file = try root.createFile(io, file_name, .{ .exclusive = true });
        defer file.close(io);
        var sink: FileSink = .{ .session = self, .file = file };
        self.state_value.store(.recording, .release);
        self.startup_value.store(.ready, .release);
        try self.event(.ready);
        while (!self.terminal_accepted.load(.acquire)) {
            try self.checkAbort();
            try self.chargeStep();
            switch (try self.exporter.?.writeStep(.{ .context = &sink, .writeAt = FileSink.writeAt }, self.options.limits.bytes_per_step)) {
                .idle, .would_block => self.pause(),
                .progress, .frame_accepted => {},
                .failed => return self.result.write_error orelse error.ExportFailed,
                .terminal_accepted => {
                    self.terminal_accepted.store(true, .release);
                    self.state_value.store(.awaiting_producer, .release);
                    try self.event(.terminal_accepted);
                },
            }
        }
        // Storage.finish publishes terminal READY before producer.closed. Do
        // not call completion at acknowledgement: wait for explicit release of
        // the entire producer, even when its closed flag already appears true.
        while (!self.handed_off.load(.acquire)) {
            try self.checkAbort();
            try self.chargeStep();
            self.pause();
        }
        self.state_value.store(.finalizing, .release);
        try self.checkAbort();
        const accepted = try self.exporter.?.completion();
        if (accepted.total_bytes != self.result.confirmed_file_bytes or accepted.total_bytes != (try file.stat(io)).size) return error.ExportByteCountMismatch;
        self.result.accepted = accepted;
        try self.event(.before_sync);
        try self.checkAbort();
        try file.sync(io);
        self.result.file_sync_completed = true;
        try self.event(.after_sync);
        try self.checkAbort();
        _ = try self.exporter.?.completion();
        if (self.original_pcm_capture) |capture| self.original_pcm_candidate = try capture.finish(&self.exporter.?);
        try self.event(.before_commit);
        try self.checkAbort();
        _ = try self.exporter.?.completion();
        if (self.gate.cmpxchgStrong(.open, .committing, .acq_rel, .acquire)) |old| {
            return if (old == .cancelled) error.Cancelled else error.ExportFailed;
        }
        self.state_value.store(.committing, .release);
        try self.event(.commit_entered);
        // fresh_directory closes private handles and performs renamePreserve.
        // Gate closure is NOT publication success; its returned result is.
    }
};

const FileSink = struct {
    session: *Session,
    file: std.Io.File,
    fn writeAt(context: *anyopaque, offset: u64, bytes: []const u8) recording.WriteResult {
        const self: *FileSink = @ptrCast(@alignCast(context));
        const session = self.session;
        if (offset != session.result.confirmed_file_bytes) return .failed;
        _ = std.math.add(u64, offset, @intCast(bytes.len)) catch return .failed;
        session.event(.before_write) catch |err| {
            session.result.write_error = err;
            return .failed;
        };
        var action: WriteAction = .normal;
        if (builtin.is_test) if (session.options.testing_hooks) |hooks| if (hooks.before_write) |callback| {
            action = callback(hooks.context, offset, bytes.len);
        };
        const result = confirmed_sink.write(session.io, self.file, offset, session.result.confirmed_file_bytes, bytes, action, &session.result.write_error);
        const n = switch (result) {
            .written => |count| count,
            else => return result,
        };
        session.result.confirmed_file_bytes += @intCast(n);
        session.confirmed_file_bytes.store(session.result.confirmed_file_bytes, .release);
        return .{ .written = n };
    }
};

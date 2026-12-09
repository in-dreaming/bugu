//! Offline, non-RT file publication for ChunkRecordingV1.
//! Reuses the fresh-directory transaction; no filesystem work reaches Render.
const std = @import("std");
const trace = @import("sme-trace");
const recording = trace.chunk_recording;
const pcm = trace.chunk_pcm_proof;
pub const publication = @import("sme-author-publication");
pub const file_name = "recording.smechn";

pub const Limits = struct {
    /// Includes idle and zero-byte calls. Exhaustion irreversibly abandons this
    /// attempt; it does not retry capture or extend a queue.
    max_steps: u64,
    bytes_per_step: usize,
};
pub const Progress = enum { not_ready, would_block, progress, frame_accepted, complete };
pub const Status = struct {
    publication: publication.PublicationStatus = .{},
    steps_used: u64 = 0,
    confirmed_file_bytes: u64 = 0,
    write_error: ?anyerror = null,
    /// Genuine acceptance from our private file sink. This field alone never
    /// means a public artifact exists; check publication.payload_published.
    accepted: ?recording.ExportCompletion = null,
    file_sync_completed: bool = false,
    recording_cleanup_error: ?anyerror = null,
};
pub const Published = struct {
    completion: recording.ExportCompletion,
    file_sync_completed: bool,
    publication_scope: enum { fresh_directory_no_replace } = .fresh_directory_no_replace,
    /// File.sync does not sync directory entries or prove power-loss survival.
    os_crash_durability_not_attested: void = {},
    runtime_replay_validation_required: void = {},
};

/// Only returned after the same no-replace publication as Published succeeds.
/// The proof is validated original-render evidence under Capture's trusted host
/// contract, not an authenticity, runtime acceptance, or crash-durability claim.
pub const PublishedWithOriginalPcm = struct {
    published: Published,
    original_pcm: pcm.Proof,
};

/// Trusted offline host code. The callback controls capture/pacing and may call
/// step between its own already-authorized runtime operations. No audio or
/// capture callback is called by step. Returning before complete abandons output.
///
/// All capture, failure/finalization, and exporter access must be serialized.
/// After run returns, Control remains excluded until publish returns. The
/// callback must return even after recording fails; the host may continue audio
/// independently. It must not retry an already executed musical operation based
/// on a recorder/export error. No RT caller, concurrent Control producer, hidden
/// queue, unbounded wait, or duration-sized buffering is supported here.
pub const Driver = struct {
    context: *anyopaque,
    run: *const fn (*anyopaque, *Session) anyerror!void,
};

/// Borrowed only during Driver.run. Opaque so the driver cannot ack a lease,
/// supply its own sink, or pass a forged acceptance receipt to publication.
pub const Session = opaque {
    /// At most one positional write, bounded by bytes_per_step; hashing and I/O
    /// run on this non-RT host thread. not_ready requires host capture/flush or
    /// finish; would_block means a zero-byte write. Neither means completion.
    /// Host pacing/waits must themselves be finite and remain outside audio.
    pub fn step(self: *Session) anyerror!Progress {
        const impl: *SessionImpl = @ptrCast(@alignCast(self));
        if (impl.failure) |err| return err;
        return impl.advance() catch |err| {
            impl.failure = err;
            // Signal recorder failure immediately, even if Driver catches the
            // error and continues running audio before it returns.
            impl.exporter.abandonArtifact() catch {};
            return err;
        };
    }
};

const FileSink = struct {
    io: std.Io,
    file: std.Io.File,
    status: *Status,

    fn writeAt(context: *anyopaque, offset: u64, bytes: []const u8) recording.WriteResult {
        const self: *FileSink = @ptrCast(@alignCast(context));
        if (offset != self.status.confirmed_file_bytes) return .failed;
        _ = std.math.add(u64, offset, @intCast(bytes.len)) catch return .failed;
        // Do not use writePositionalAll: a single bounded syscall result is our
        // exact acceptance boundary. ANY error may conceal a physical prefix
        // (even the complete terminal), so never retry or infer success from EOF.
        const n = self.file.writePositional(self.io, &.{bytes}, offset) catch |err| {
            self.status.write_error = err;
            return .uncertain;
        };
        if (n > bytes.len) return .uncertain;
        self.status.confirmed_file_bytes += @intCast(n);
        return .{ .written = n };
    }
    fn sink(self: *FileSink) recording.Sink {
        return .{ .context = self, .writeAt = writeAt };
    }
};

const SessionImpl = struct {
    exporter: *recording.Exporter,
    file_sink: FileSink,
    limits: Limits,
    status: *Status,
    complete: bool = false,
    failure: ?anyerror = null,

    fn advance(self: *SessionImpl) !Progress {
        if (self.complete) {
            _ = try self.exporter.completion(); // Detect a late host failure.
            return .complete; // No second ack, write, or step-budget charge.
        }
        if (self.status.steps_used == self.limits.max_steps) return error.ExportWorkLimit;
        self.status.steps_used += 1;
        return switch (try self.exporter.writeStep(self.file_sink.sink(), self.limits.bytes_per_step)) {
            .idle => .not_ready,
            .would_block => .would_block,
            .progress => .progress,
            .frame_accepted => .frame_accepted,
            .failed => self.status.write_error orelse error.ExportFailed,
            .terminal_accepted => blk: {
                _ = try self.exporter.completion();
                self.complete = true;
                break :blk .complete;
            },
        };
    }
};

const Writer = struct {
    storage: *recording.Storage,
    scratch: *recording.Scratch,
    driver: Driver,
    limits: Limits,
    status: *Status,
    original_pcm_capture: ?*pcm.Capture = null,
    // Never exposed through Session or Status, including while rename is pending.
    original_pcm_candidate: ?pcm.Proof = null,

    fn cleanup(self: *Writer, exporter: *recording.Exporter) void {
        exporter.abandonArtifact() catch |err| {
            self.status.recording_cleanup_error = err;
            return;
        };
        // Driver has returned and the API requires exclusive Control ownership.
        // Stop only recording; no runtime command, Render, shutdown, or retry.
        self.storage.serviceFailure();
        exporter.discardRemaining() catch |err| {
            self.status.recording_cleanup_error = err;
            return;
        };
        exporter.deinit() catch |err| {
            self.status.recording_cleanup_error = err;
        };
    }

    fn write(context: *anyopaque, io: std.Io, root: std.Io.Dir) !void {
        const self: *Writer = @ptrCast(@alignCast(context));
        // Initializing here means an existing destination/reservation failure
        // does not attach an exporter or consume any recording ownership.
        var exporter = try recording.Exporter.init(self.storage, self.scratch);
        var detached = false;
        defer if (!detached) self.cleanup(&exporter);
        const file = try root.createFile(io, file_name, .{ .exclusive = true });
        defer file.close(io);
        var session: SessionImpl = .{
            .exporter = &exporter,
            .file_sink = .{ .io = io, .file = file, .status = self.status },
            .limits = self.limits,
            .status = self.status,
        };
        try self.driver.run(self.driver.context, @ptrCast(&session));
        if (session.failure) |err| return err; // A swallowed error stays fatal.
        if (!session.complete) return error.ExportNotFinished;
        const accepted = try exporter.completion();
        if (accepted.total_bytes != self.status.confirmed_file_bytes or
            accepted.total_bytes != (try file.stat(io)).size) return error.ExportByteCountMismatch;
        self.status.accepted = accepted;
        try file.sync(io);
        self.status.file_sync_completed = true;
        // A failure arriving during sync still cannot authorize publication.
        // The host exclusion contract also covers callback return through rename.
        _ = try exporter.completion();
        if (self.original_pcm_capture) |capture| {
            // Finish against this real exporter, after confirmed terminal bytes,
            // exact file length and sync. Capture validates identity and complete
            // original render frontiers before a candidate can exist.
            self.original_pcm_candidate = try capture.finish(&exporter);
        }
        try exporter.deinit();
        detached = true;
    }
};

/// Publish name/recording.smechn through the EXISTING no-replace directory
/// transaction. Storage and Scratch are caller-owned, address-stable fixed RAM.
/// Storage must be initialized and never previously attached to an exporter.
/// The driver must finish the real producer and drain through Session.complete.
/// Existing APIs, formats, legacy limits, and runtime/audio behavior are unchanged.
///
/// This is an offline serialized file publisher, not a general asynchronous
/// export worker. The finite budget counts progress calls, not filesystem latency.
/// Private retained containers and cleanup failures have the exact existing
/// PublicationStatus semantics; their outer names are not safe deletion tokens.
pub fn publish(io: std.Io, parent: std.Io.Dir, name: []const u8, storage: *recording.Storage, scratch: *recording.Scratch, driver: Driver, limits: Limits, status: *Status) !Published {
    status.* = .{};
    if (limits.max_steps == 0 or limits.bytes_per_step == 0) return error.InvalidLimits;
    var writer: Writer = .{ .storage = storage, .scratch = scratch, .driver = driver, .limits = limits, .status = status };
    try publication.publish(io, parent, name, .{ .context = &writer, .write = Writer.write }, .none, &status.publication);
    // No fallible operation after the existing no-replace commit.
    return .{ .completion = status.accepted.?, .file_sync_completed = status.file_sync_completed };
}

/// Explicit OFFLINE original-PCM mode. Initialize capture immediately after the
/// successful original begin against this same address-stable Storage. Driver
/// appends each actual successful original Render observation and its untouched
/// output before reuse, then closes the producer and drains Session to complete.
/// The existing serialized host exclusion also covers Capture through return.
/// Do not copy, mutate, independently finish, or reuse the consumed Capture.
///
/// Every unsuccessful call permanently fails this capture attempt, even invalid
/// limits, a foreign Storage, or an existing destination before Driver runs.
/// Existing publish retains its original behavior. Status still reports only
/// write acceptance and filesystem publication, never an original PCM proof.
/// A private validated candidate is returned only after the no-replace commit;
/// it is not written as a second file. The caller retains/serializes that proof
/// with the immutable source and still performs full runtime replay validation.
pub fn publishWithOriginalPcm(io: std.Io, parent: std.Io.Dir, name: []const u8, storage: *recording.Storage, scratch: *recording.Scratch, capture: *pcm.Capture, driver: Driver, limits: Limits, status: *Status) !PublishedWithOriginalPcm {
    status.* = .{};
    errdefer capture.fail();
    if (capture.phase != .active) return error.InvalidState;
    // Reject a foreign/stale opt-in before the Driver can execute any audio.
    // Capture.finish repeats the binding check after the serialized callback.
    if (capture.storage != storage or storage.bound_address != @intFromPtr(storage) or
        storage.storage_id != capture.storage_id or storage.incarnation != capture.incarnation or
        storage.storage_generation != capture.storage_generation or
        !std.meta.eql(storage.preamble, capture.preamble)) return error.ProofBindingMismatch;
    if (limits.max_steps == 0 or limits.bytes_per_step == 0) return error.InvalidLimits;
    var writer: Writer = .{
        .storage = storage,
        .scratch = scratch,
        .driver = driver,
        .limits = limits,
        .status = status,
        .original_pcm_capture = capture,
    };
    try publication.publish(io, parent, name, .{ .context = &writer, .write = Writer.write }, .none, &status.publication);
    // Both values were fully validated before commit. No fallible postcommit work.
    return .{
        .published = .{ .completion = status.accepted.?, .file_sync_completed = status.file_sync_completed },
        .original_pcm = writer.original_pcm_candidate.?,
    };
}

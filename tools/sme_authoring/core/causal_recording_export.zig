//! Bounded host-only causal export. The sole writer stages private bytes and
//! returns; the host joins it before ANY no-replace publication is attempted.
//! A transport terminal, physical EOF or successful sync alone cannot publish.
const std = @import("std");
const builtin = @import("builtin");
const causal = @import("bugu_audio").music.CausalRecordingV1;
const format = causal.Format;
const sink = @import("sme-author-confirmed-file-sink");
pub const publication = @import("sme-author-publication");
pub const file_name = "recording.smecau";
pub const pcm_file_name = "original.causalpcm";
pub const WriteAction = sink.WriteAction;
pub const Limits = struct { max_steps: u64 = 10_000_000, bytes_per_step: usize = 4096, max_bytes: u64 = format.max_file_bytes };
pub const Event = enum { ready, before_write, terminal_accepted, before_sync, after_sync, writer_returned, writer_joined, before_publish };
pub const TestingHooks = struct {
    context: *anyopaque,
    on_event: ?*const fn (*anyopaque, Event) anyerror!void = null,
    before_write: ?*const fn (*anyopaque, u64, usize) WriteAction = null,
};
pub const Options = struct { limits: Limits = .{}, idle_sleep_ns: u64 = 1_000_000, testing_hooks: ?*TestingHooks = null };
const Gate = enum(u8) { open, cancelled, failed, publishing, published };
pub const Startup = enum(u8) { pending, ready, failed };
pub const Result = struct {
    failure: ?anyerror = null,
    write_error: ?anyerror = null,
    cleanup_error: ?anyerror = null,
    writer_joined: bool = false,
    terminal_acknowledged: bool = false,
    confirmed_file_bytes: u64 = 0,
    steps_used: u64 = 0,
    staging_synced: bool = false,
    copied_file_synced: bool = false,
    pcm_file_synced: bool = false,
    staging_container_retained: bool = false,
    staging_cleanup: enum { not_needed, pending, removed, incomplete } = .not_needed,
    publication: publication.PublicationStatus = .{},
    published: bool = false,
    /// No directory fsync/crash-durability assertion is made.
    crash_durability_not_attested: void = {},
};
pub const Snapshot = struct { startup: Startup, writer_returned: bool, writer_joined: bool, cancelled: bool, failed: bool, terminal_acknowledged: bool, confirmed_file_bytes: u64 };

/// Pinned one-shot host owner. io/parent/storage/hooks and this object remain
/// alive until actual writer join, including every failure and cancellation.
/// start/finishAndPublish require host exclusion; cancel/status are concurrent.
pub const Session = struct {
    address: usize = 0,
    io: std.Io = undefined,
    parent: std.Io.Dir = undefined,
    storage: *causal.Storage = undefined,
    options: Options = .{},
    thread: ?std.Thread = null,
    stage_dir: ?std.Io.Dir = null,
    immutable_file: ?std.Io.File = null,
    result: Result = .{},
    gate: std.atomic.Value(Gate) = .init(.open),
    startup: std.atomic.Value(Startup) = .init(.pending),
    returned: std.atomic.Value(bool) = .init(false),
    joined: std.atomic.Value(bool) = .init(false),
    acknowledged: std.atomic.Value(bool) = .init(false),
    failed_value: std.atomic.Value(bool) = .init(false),
    confirmed: std.atomic.Value(u64) = .init(0),
    publish_attempted: bool = false,

    pub fn start(self: *Session, io: std.Io, parent: std.Io.Dir, storage: *causal.Storage, options: Options) !void {
        if (self.address != 0) return error.AlreadyStarted;
        if (storage.address != storage or storage.header == null or storage.comparison_only or storage.order_prerequisite_only or storage.pool.producerClosed()) return error.InvalidState;
        if (options.limits.max_steps == 0 or options.limits.bytes_per_step == 0 or options.limits.bytes_per_step > 64 * 1024 or options.limits.max_bytes == 0 or options.limits.max_bytes > format.max_file_bytes or options.idle_sleep_ns > std.time.ns_per_s) return error.InvalidLimits;
        if (!builtin.is_test and options.testing_hooks != null) return error.TestHooksUnavailable;
        if (storage.export_claimed.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return error.ExportAlreadyClaimed;
        self.address = @intFromPtr(self);
        self.io = io;
        self.parent = parent;
        self.storage = storage;
        self.options = options;
        self.thread = std.Thread.spawn(.{ .stack_size = 512 * 1024 }, writerMain, .{self}) catch |err| {
            self.fail(err);
            self.startup.store(.failed, .release);
            self.returned.store(true, .release);
            return;
        };
    }
    fn check(self: *const Session) !void {
        if (self.address == 0 or self.address != @intFromPtr(self)) return error.StaleSession;
    }
    pub fn waitReady(self: *const Session) !void {
        try self.check();
        while (true) switch (self.startup.load(.acquire)) {
            .pending => std.Thread.yield() catch {},
            .ready => return,
            .failed => return error.StartupFailed,
        };
    }
    pub fn status(self: *const Session) !Snapshot {
        try self.check();
        const gate = self.gate.load(.acquire);
        return .{ .startup = self.startup.load(.acquire), .writer_returned = self.returned.load(.acquire), .writer_joined = self.joined.load(.acquire), .cancelled = gate == .cancelled, .failed = self.failed_value.load(.acquire), .terminal_acknowledged = self.acknowledged.load(.acquire), .confirmed_file_bytes = self.confirmed.load(.acquire) };
    }
    pub fn cancel(self: *Session) !enum { accepted, already_cancelled, already_failed, too_late } {
        try self.check();
        if (self.gate.cmpxchgStrong(.open, .cancelled, .acq_rel, .acquire)) |old| return switch (old) {
            .cancelled => .already_cancelled,
            .failed => .already_failed,
            else => .too_late,
        };
        self.storage.failExport();
        return .accepted;
    }
    fn event(self: *Session, value: Event) !void {
        if (builtin.is_test) if (self.options.testing_hooks) |hooks| if (hooks.on_event) |callback| try callback(hooks.context, value);
    }
    fn fail(self: *Session, err: anyerror) void {
        self.failed_value.store(true, .release);
        if (self.result.failure == null) self.result.failure = err;
        _ = self.gate.cmpxchgStrong(.open, .failed, .acq_rel, .acquire);
        self.storage.failExport();
    }
    fn abort(self: *Session) !void {
        if (self.gate.load(.acquire) == .cancelled) return error.Cancelled;
        if (self.storage.recordingFailure() != .none) return error.RecordingIncomplete;
    }
    fn charge(self: *Session) !void {
        if (self.result.steps_used >= self.options.limits.max_steps) return error.ExportWorkLimit;
        self.result.steps_used += 1;
    }
    fn pause(self: *Session) void {
        if (self.options.idle_sleep_ns == 0) std.Thread.yield() catch {} else std.Io.sleep(self.io, .fromNanoseconds(@intCast(self.options.idle_sleep_ns)), .awake) catch {};
    }
    fn reserveStage(self: *Session) !std.Io.Dir {
        if (!@hasDecl(std.Io.File.Permissions, "fromMode") or !@hasDecl(std.Io.File.Permissions, "toMode")) return error.OperationUnsupported;
        for (0..16) |_| {
            var entropy: [16]u8 = undefined;
            self.io.random(&entropy);
            var buffer: [64]u8 = undefined;
            const name = try std.fmt.bufPrint(&buffer, ".sme-causal-{s}", .{std.fmt.bytesToHex(entropy, .lower)});
            self.parent.createDir(self.io, name, .fromMode(0o700)) catch |err| switch (err) {
                error.PathAlreadyExists => continue,
                else => return err,
            };
            self.result.staging_container_retained = true;
            const dir = try self.parent.openDir(self.io, name, .{ .follow_symlinks = false });
            errdefer dir.close(self.io);
            if ((try dir.stat(self.io)).permissions.toMode() & 0o777 != 0o700) return error.AccessDenied;
            return dir;
        }
        return error.PathAlreadyExists;
    }
    fn writerMain(self: *Session) void {
        self.writeStage() catch |err| self.fail(err);
        if (self.startup.load(.acquire) == .pending) self.startup.store(.failed, .release);
        self.event(.writer_returned) catch |err| self.fail(err);
        self.returned.store(true, .release);
    }
    fn writeStage(self: *Session) !void {
        try self.abort();
        self.stage_dir = try self.reserveStage();
        const dir = self.stage_dir.?;
        const file = try dir.createFile(self.io, "staging", .{ .exclusive = true, .permissions = .fromMode(0o600) });
        var writer_open = true;
        defer if (writer_open) file.close(self.io);
        self.result.staging_cleanup = .pending;
        self.startup.store(.ready, .release);
        try self.event(.ready);
        while (!self.result.terminal_acknowledged) {
            try self.abort();
            try self.charge();
            const lease = (try self.storage.pool.tryLease()) orelse {
                self.pause();
                continue;
            };
            // Even uncertain/failing writes release their lease, never treating
            // reclamation as acknowledgement. Independent failure stays sticky.
            defer self.storage.pool.release(lease) catch |err| self.fail(err);
            switch (lease.kind) {
                .data => {
                    const bytes = try self.storage.pool.bytes(lease);
                    var cursor: usize = 0;
                    while (cursor < bytes.len) {
                        try self.abort();
                        try self.charge();
                        const count = @min(bytes.len - cursor, self.options.limits.bytes_per_step);
                        if (self.result.confirmed_file_bytes > self.options.limits.max_bytes or count > self.options.limits.max_bytes - self.result.confirmed_file_bytes) return error.ExportByteLimit;
                        try self.event(.before_write);
                        var action: WriteAction = .normal;
                        if (builtin.is_test) if (self.options.testing_hooks) |hooks| if (hooks.before_write) |callback| {
                            action = callback(hooks.context, self.result.confirmed_file_bytes, count);
                        };
                        switch (sink.write(self.io, file, self.result.confirmed_file_bytes, self.result.confirmed_file_bytes, bytes[cursor..][0..count], action, &self.result.write_error)) {
                            .written => |n| {
                                self.result.confirmed_file_bytes += n;
                                self.confirmed.store(self.result.confirmed_file_bytes, .release);
                                cursor += n;
                                if (n == 0) self.pause();
                            },
                            .would_block => self.pause(),
                            .failed, .uncertain => return self.result.write_error orelse error.UnconfirmedWrite,
                        }
                    }
                },
                .terminal => {
                    const terminal = try self.storage.pool.terminalValue(lease);
                    if (terminal.outcome != .complete or terminal.reason != 0) return error.RecordingIncomplete;
                    if (terminal.byte_count != self.result.confirmed_file_bytes) return error.ExportByteCountMismatch;
                    self.result.terminal_acknowledged = true;
                    self.acknowledged.store(true, .release);
                    try self.event(.terminal_accepted);
                },
            }
        }
        while (!self.storage.pool.producerClosed()) {
            try self.abort();
            try self.charge();
            self.pause();
        }
        try self.abort();
        _ = try self.storage.pool.completion();
        if ((try file.stat(self.io)).size != self.result.confirmed_file_bytes) return error.ExportByteCountMismatch;
        try self.event(.before_sync);
        try file.sync(self.io);
        self.result.staging_synced = true;
        try self.event(.after_sync);
        try self.abort();
        // The joined host receives only an unlinked read-only inode capability.
        const before = try file.stat(self.io);
        if (before.kind != .file or before.nlink != 1) return error.InvalidPrivateFile;
        try file.setPermissions(self.io, std.Io.File.Permissions.fromMode(0o400));
        const reader = try dir.openFile(self.io, "staging", .{ .mode = .read_only, .follow_symlinks = false, .resolve_beneath = true, .allow_directory = false });
        errdefer reader.close(self.io);
        const after = try reader.stat(self.io);
        if (after.kind != .file or after.inode != before.inode or after.size != before.size or after.nlink != 1) return error.PrivateFileChanged;
        try dir.deleteFile(self.io, "staging");
        self.result.staging_cleanup = .removed;
        if ((try reader.stat(self.io)).nlink != 0) return error.PrivateFileChanged;
        file.close(self.io);
        writer_open = false;
        self.immutable_file = reader;
    }

    /// Called only after real Session seal/failed-close handed off the assembler.
    /// A premature call does not stop audio, join producers, or close evidence.
    /// Once accepted, this always joins and cleans up, even on failed evidence.
    pub fn finishAndPublish(self: *Session, destination: []const u8) !Result {
        try self.check();
        if (self.publish_attempted) return error.AlreadyFinished;
        if (!self.storage.pool.producerClosed()) return error.ProducerHandoffRequired;
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
        self.joined.store(true, .release);
        self.result.writer_joined = true;
        self.storage.export_joined.store(true, .release);
        self.storage.pool.markWriterJoined() catch |err| self.fail(err);
        self.event(.writer_joined) catch |err| self.fail(err);
        self.publish_attempted = true;
        defer self.cleanup();
        self.finishChecked(destination) catch |err| self.fail(err);
        // Cleanup must be reflected in the returned result, so run explicitly
        // before copying it. The deferred second call is a harmless no-op.
        self.cleanup();
        return self.result;
    }
    fn finishChecked(self: *Session, destination: []const u8) !void {
        if (self.result.failure) |err| return err;
        try self.abort();
        if (!self.result.writer_joined or !self.result.terminal_acknowledged or !self.result.staging_synced) return error.IncompleteExport;
        const transport_terminal = try self.storage.pool.completion();
        const terminal = self.storage.sealed_terminal orelse return error.MissingCausalTerminal;
        if (transport_terminal.outcome != .complete or transport_terminal.reason != 0 or transport_terminal.byte_count != self.result.confirmed_file_bytes or terminal.file_bytes != self.result.confirmed_file_bytes) return error.ExportByteCountMismatch;
        const reader = self.immutable_file orelse return error.MissingImmutableStage;
        const info = try reader.stat(self.io);
        if (info.kind != .file or info.nlink != 0 or info.size != terminal.file_bytes) return error.PrivateFileChanged;
        const proof = try format.PcmProof.init(self.storage.header.?, terminal);
        try proof.requireBinding(self.storage.header.?, terminal);
        try self.event(.before_publish);
        try self.abort();
        if (self.gate.cmpxchgStrong(.open, .publishing, .acq_rel, .acquire)) |old| return if (old == .cancelled) error.Cancelled else error.RecordingIncomplete;
        try publication.publish(self.io, self.parent, destination, .{ .context = self, .write = copyPayload }, .none, &self.result.publication);
        self.result.published = true;
        self.gate.store(.published, .release);
    }
    fn copyPayload(raw: *anyopaque, io: std.Io, root: std.Io.Dir) !void {
        const self: *Session = @ptrCast(@alignCast(raw));
        errdefer |err| self.fail(err);
        const terminal = self.storage.sealed_terminal orelse return error.MissingCausalTerminal;
        const input = self.immutable_file orelse return error.MissingImmutableStage;
        const output = try root.createFile(io, file_name, .{ .exclusive = true });
        defer output.close(io);
        var buffer: [4096]u8 = undefined;
        var offset: u64 = 0;
        while (offset < terminal.file_bytes) {
            try self.abort();
            try self.charge();
            const count: usize = @intCast(@min(terminal.file_bytes - offset, buffer.len));
            const actual = try input.readPositional(io, &.{buffer[0..count]}, offset);
            if (actual == 0 or actual > count) return error.UnexpectedEof;
            try self.copyWrites(output, offset, buffer[0..actual]);
            offset += actual;
        }
        if ((try input.stat(io)).size != offset or (try output.stat(io)).size != offset) return error.ExportByteCountMismatch;
        try self.abort();
        try output.sync(io);
        self.result.copied_file_synced = true;
        const proof = try format.PcmProof.init(self.storage.header.?, terminal);
        var proof_buffer: [format.pcm_proof_bytes]u8 = undefined;
        const proof_bytes = try format.encodePcmProof(proof, &proof_buffer);
        const pcm_file = try root.createFile(io, pcm_file_name, .{ .exclusive = true });
        defer pcm_file.close(io);
        try self.copyWrites(pcm_file, 0, proof_bytes);
        if ((try pcm_file.stat(io)).size != proof_bytes.len) return error.ExportByteCountMismatch;
        try self.abort();
        try pcm_file.sync(io);
        self.result.pcm_file_synced = true;
        try proof.requireBinding(self.storage.header.?, self.storage.sealed_terminal.?);
        try self.abort();
        // Callback returns only after both confirmed/synced copies. The trusted
        // fresh_directory primitive closes private handles then renamePreserve.
    }
    fn copyWrites(self: *Session, file: std.Io.File, base_offset: u64, bytes: []const u8) !void {
        var cursor: usize = 0;
        while (cursor < bytes.len) {
            try self.abort();
            try self.charge();
            const count = @min(bytes.len - cursor, self.options.limits.bytes_per_step);
            var write_error: ?anyerror = null;
            switch (sink.write(self.io, file, base_offset + cursor, base_offset + cursor, bytes[cursor..][0..count], .normal, &write_error)) {
                .written => |n| {
                    cursor += n;
                    if (n == 0) self.pause();
                },
                .would_block => self.pause(),
                .failed, .uncertain => {
                    self.result.write_error = write_error;
                    return write_error orelse error.UnconfirmedWrite;
                },
            }
        }
    }
    fn cleanup(self: *Session) void {
        // The writer is actually joined and assembler actually handed off.
        // Failure cleanup reclaims transport cells but never resurrects success.
        if (!self.joined.load(.acquire)) return;
        if (self.immutable_file) |file| {
            file.close(self.io);
            self.immutable_file = null;
        }
        while (true) {
            const lease = self.storage.pool.tryLease() catch |err| {
                self.result.cleanup_error = err;
                break;
            };
            if (lease) |value| self.storage.pool.release(value) catch |err| {
                self.result.cleanup_error = err;
                break;
            } else break;
        }
        if (self.stage_dir) |dir| {
            if (self.result.staging_cleanup == .pending) {
                dir.deleteFile(self.io, "staging") catch |err| {
                    self.result.cleanup_error = err;
                    self.result.staging_cleanup = .incomplete;
                };
                if (self.result.staging_cleanup == .pending) self.result.staging_cleanup = .removed;
            }
            dir.close(self.io);
            self.stage_dir = null;
        }
    }
};

//! Test-private RCF3 continuous capture spool. One assembler, exactly four
//! encoded pages, and one real asynchronous file writer. No runtime owner is
//! imported or called here. Payload grammar and causal preflight belong to the
//! fixture root; an intact byte chain alone is not a causal completeness proof.
//!
//! Keep the capture session, hooks, Spool and file alive until finish returns:
//! finish performs the actual Thread.join, including after failure. A blocked
//! hook or filesystem operation cannot be timed out into permission to free.
//! Readers borrow the completed file and caller-owned one-page scratch.
const std = @import("std");
const t = std.testing;
pub const transport = @import("sme-capture-page-transport");
pub const capture = @import("sme-capture-handoff-control");

pub const page_bytes = transport.page_bytes;
pub const encoded_pool_bytes = transport.data_bytes;
pub const max_file_bytes: u64 = 64 * 1024 * 1024;
pub const max_work_steps: u64 = 64 * 1024 * 1024;
pub const frame_bytes: usize = 120;
pub const terminal_bytes: usize = 32;
pub const format_version: u32 = 1;
pub const file_name = "continuous.rcf3";
pub const Reservation = transport.Reservation;

comptime {
    if (transport.data_cell_count != 4 or page_bytes != 64 * 1024 or encoded_pool_bytes != 256 * 1024)
        @compileError("RCF3 requires exactly four 64 KiB transport cells");
}

pub const State = enum(u8) { recording, awaiting_handoff, failed, complete };
pub const Event = enum { lease_acquired, before_write, terminal_accepted, before_sync };
pub const WriteAction = union(enum) {
    normal,
    short: usize,
    zero,
    fail,
    write_then_fail,
    write_prefix_then_fail: usize,
};
/// These callbacks run only on the sink writer. A lease_acquired callback may
/// hold the actual lease to exercise pool exhaustion. No callback receives a
/// file handle or receipt and no callback can manufacture a successful write.
pub const TestingHooks = struct {
    context: *anyopaque,
    on_event: ?*const fn (*anyopaque, Event) anyerror!void = null,
    before_write: ?*const fn (*anyopaque, u64, usize) WriteAction = null,
};
pub const Options = struct {
    work_steps: u64 = max_work_steps,
    idle_sleep_ns: u64 = 50_000,
    testing_hooks: ?*TestingHooks = null,
};
/// Independent observations, never a coherent producer frontier.
pub const Snapshot = struct {
    state: State,
    failure: capture.Failure,
    writer_returned: bool,
    joined: bool,
    handed_off: bool,
    terminal_accepted: bool,
    confirmed_bytes: u64,
    confirmed_pages: u64,
    steps_used: u64,
    maximum_cells_in_use: usize,
};

pub const Spool = struct {
    // A pointer keeps Spool initialization small; this is the only encoded
    // allocation. Pool payloads stay uninitialized until direct encoding.
    pool: *transport.Pool,
    session: capture.Session,
    options: Options,
    temporary: t.TmpDir,
    file: std.Io.File,
    thread: ?std.Thread = null,
    state: std.atomic.Value(State) = .init(.recording),
    handed_off: std.atomic.Value(bool) = .init(false),
    writer_returned: std.atomic.Value(bool) = .init(false),
    joined: std.atomic.Value(bool) = .init(false),
    terminal_accepted: std.atomic.Value(bool) = .init(false),
    confirmed_bytes: std.atomic.Value(u64) = .init(0),
    confirmed_pages: std.atomic.Value(u64) = .init(0),
    steps_used: std.atomic.Value(u64) = .init(0),
    // Assembler-only until explicit handoff.
    producer_payload_bytes: u64 = 0,
    producer_record_count: u64 = 0,
    terminal_staged: bool = false,
    // Writer-owned, immutable only after actual join. These are the public
    // completed-file metadata; use snapshot() for any live observations.
    bytes_written: u64 = 0,
    pages_written: u64 = 0,
    records_written: u64 = 0,
    payload_bytes_written: u64 = 0,
    final_digest: [32]u8 = @splat(0),
    writer_error: ?anyerror = null,
    file_sync_completed: bool = false,
    retired: bool = false,

    pub fn create(session: capture.Session) !*Spool {
        return createWithOptions(session, .{});
    }

    pub fn createWithOptions(session: capture.Session, options: Options) !*Spool {
        try capture.validate(session);
        if (try capture.failure(session) != .none) return error.CaptureFailed;
        if (options.work_steps == 0 or options.work_steps > max_work_steps or options.idle_sleep_ns > std.time.ns_per_s)
            return error.InvalidLimits;
        const self = try t.allocator.create(Spool);
        errdefer t.allocator.destroy(self);
        const pool = try t.allocator.create(transport.Pool);
        errdefer t.allocator.destroy(pool);
        pool.initStorageInPlace();
        try pool.initInPlace(session.descriptor.incarnation);
        var temporary = t.tmpDir(.{});
        errdefer temporary.cleanup();
        const file = try temporary.dir.createFile(t.io, file_name, .{ .read = true });
        errdefer file.close(t.io);
        self.* = .{ .pool = pool, .session = session, .options = options, .temporary = temporary, .file = file };
        self.thread = try std.Thread.spawn(.{ .stack_size = 512 * 1024 }, writerMain, .{self});
        return self;
    }

    /// Assembler-only, nonblocking. Reservation automatically seals an old
    /// page when needed. PoolFull is permanent capture failure, never a retry.
    pub fn reserveRecord(self: *Spool, length: usize) !Reservation {
        try self.checkProducer();
        if (length > max_file_bytes - frame_bytes - terminal_bytes or
            self.producer_payload_bytes > max_file_bytes - frame_bytes - terminal_bytes - length)
        {
            self.fail(.byte_budget);
            return error.ByteBudget;
        }
        return self.pool.reserveRecord(length) catch |err| {
            self.fail(if (err == error.PoolFull) .queue_full else .transport_failure);
            return err;
        };
    }

    pub fn writable(self: *Spool, reservation: Reservation) ![]u8 {
        try self.checkProducer();
        return self.pool.writable(reservation) catch |err| {
            self.fail(.transport_failure);
            return err;
        };
    }

    pub fn commitRecord(self: *Spool, reservation: Reservation, actual_length: usize) !void {
        try self.checkProducer();
        self.pool.commitRecord(reservation, actual_length) catch |err| {
            self.fail(.transport_failure);
            return err;
        };
        // Pool performed checked arithmetic before publication.
        self.producer_payload_bytes += @intCast(actual_length);
        self.producer_record_count += 1;
    }

    pub fn seal(self: *Spool) !void {
        try self.checkProducer();
        self.pool.seal() catch |err| {
            self.fail(.transport_failure);
            return err;
        };
    }

    pub fn snapshot(self: *const Spool) Snapshot {
        return .{
            .state = self.state.load(.acquire),
            .failure = capture.failure(self.session) catch .invalid_state,
            .writer_returned = self.writer_returned.load(.acquire),
            .joined = self.joined.load(.acquire),
            .handed_off = self.handed_off.load(.acquire),
            .terminal_accepted = self.terminal_accepted.load(.acquire),
            .confirmed_bytes = self.confirmed_bytes.load(.acquire),
            .confirmed_pages = self.confirmed_pages.load(.acquire),
            .steps_used = self.steps_used.load(.acquire),
            .maximum_cells_in_use = self.pool.maximumCellsInUse(),
        };
    }

    /// Host-only after the real runtime final close/drain/detach and causal
    /// finalization. This operation never substitutes for those boundaries.
    /// Even a failing finish performs explicit handoff and an actual join.
    pub fn finish(self: *Spool, success: bool) !void {
        if (self.joined.load(.acquire)) {
            if (self.state.load(.acquire) != .complete) return error.CaptureFailed;
            return;
        }
        try self.publishTerminal(success);
        if (!self.handed_off.load(.acquire)) {
            try self.pool.producerHandoff();
            self.handed_off.store(true, .release);
        }
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
        // This flag is published only after the actual OS-thread join above.
        self.joined.store(true, .release);
        try self.pool.markWriterJoined();
        try self.pool.retire();
        self.retired = true;
        if (self.writer_error != null or !self.file_sync_completed or (try capture.failure(self.session)) != .none) {
            self.state.store(.failed, .release);
            return error.CaptureFailed;
        }
        self.state.store(.complete, .release);
    }

    /// Final assembler declaration in independently reserved storage. Visible
    /// terminal acceptance is intentionally NOT handoff, join or certification.
    /// Tests may stage this before finish to exercise that lifetime boundary.
    pub fn publishTerminal(self: *Spool, success: bool) !void {
        if (!success) self.fail(.cancelled);
        if (self.terminal_staged) return;
        const healthy = (capture.failure(self.session) catch .invalid_state) == .none;
        self.pool.publishTerminal(if (healthy) .complete else .failed, if (healthy) 0 else @intFromEnum(capture.failure(self.session) catch .invalid_state)) catch |err| {
            self.fail(.transport_failure);
            // An uncommitted reservation is discarded only in the failed
            // terminal path; committed evidence is still preserved.
            self.pool.publishTerminal(.failed, @intFromEnum(capture.failure(self.session) catch .invalid_state)) catch return err;
        };
        self.terminal_staged = true;
    }

    /// Caller must release any intentional testing barrier before deinit. It
    /// is deliberately legal for this to block rather than free a held lease.
    pub fn deinit(self: *Spool) void {
        if (!self.joined.load(.acquire)) self.finish(false) catch {};
        std.debug.assert(self.thread == null and self.joined.load(.acquire));
        std.debug.assert(self.retired);
        self.file.close(t.io);
        self.temporary.cleanup();
        t.allocator.destroy(self.pool);
        t.allocator.destroy(self);
    }

    fn checkProducer(self: *Spool) !void {
        try capture.validate(self.session);
        if (self.handed_off.load(.acquire) or self.terminal_staged) return error.ProducerClosed;
        if ((try capture.failure(self.session)) != .none) return error.CaptureFailed;
    }

    fn fail(self: *Spool, reason: capture.Failure) void {
        capture.fail(self.session, reason) catch {};
        self.state.store(.failed, .release);
    }

    fn failWriter(self: *Spool, err: anyerror) void {
        if (self.writer_error == null) self.writer_error = err;
        self.fail(if (err == error.ByteBudget) .byte_budget else .writer_failure);
    }

    fn pause(self: *const Spool) void {
        if (self.options.idle_sleep_ns == 0) {
            std.Thread.yield() catch {};
        } else std.Io.sleep(t.io, .fromNanoseconds(@intCast(self.options.idle_sleep_ns)), .awake) catch {};
    }

    fn event(self: *Spool, which: Event) !void {
        if (self.options.testing_hooks) |hooks| if (hooks.on_event) |callback| try callback(hooks.context, which);
    }

    fn charge(self: *Spool) !void {
        const used = self.steps_used.load(.monotonic);
        if (used >= self.options.work_steps) return error.WorkBudget;
        self.steps_used.store(used + 1, .release);
    }

    fn writerMain(self: *Spool) void {
        defer self.writer_returned.store(true, .release);
        self.runWriter() catch |err| {
            self.failWriter(err);
            // Failure is already visible. This unbounded lifetime wait does
            // no additional file/encoding work and cannot authorize freeing.
            while (!self.handed_off.load(.acquire)) self.pause();
            // After producer handoff only the fixed pool and reserved terminal
            // can remain. Drain at most four data cells and one terminal.
            if (self.pool.consumer_lease) |lease| self.pool.release(lease) catch {};
            for (0..transport.data_cell_count + 1) |_| {
                const lease = (self.pool.tryLease() catch break) orelse break;
                self.pool.release(lease) catch break;
            }
        };
    }

    fn runWriter(self: *Spool) !void {
        while (true) {
            try self.charge();
            const lease = (try self.pool.tryLease()) orelse {
                self.pause();
                continue;
            };
            // An error keeps the lease live until writerMain's bounded cleanup.
            try self.event(.lease_acquired);
            switch (lease.kind) {
                .data => {
                    const bytes = try self.pool.bytes(lease);
                    if ((try capture.failure(self.session)) == .none) {
                        if (lease.ordinal != self.pages_written) return error.InvalidEvidence;
                        try self.writeFrame(.data, false, lease.ordinal, bytes);
                        self.pages_written += 1;
                        self.payload_bytes_written += @intCast(bytes.len);
                        self.confirmed_pages.store(self.pages_written, .release);
                    }
                    try self.pool.release(lease);
                },
                .terminal => {
                    const terminal = try self.pool.terminalValue(lease);
                    self.terminal_accepted.store(true, .release);
                    try self.event(.terminal_accepted);
                    try self.pool.release(lease);
                    if ((try capture.failure(self.session)) == .none) self.state.store(.awaiting_handoff, .release);
                    while (!self.handed_off.load(.acquire)) {
                        try self.charge();
                        self.pause();
                    }
                    const completed = try self.pool.completion();
                    if (!std.meta.eql(terminal, completed)) return error.InvalidEvidence;
                    const complete = terminal.outcome == .complete and (try capture.failure(self.session)) == .none;
                    if (complete and (terminal.page_count != self.pages_written or terminal.byte_count != self.payload_bytes_written or
                        terminal.record_count != self.producer_record_count or terminal.capture_incarnation != self.session.descriptor.incarnation))
                        return error.InvalidEvidence;
                    var payload: [terminal_bytes]u8 = @splat(0);
                    put64(payload[0..8], terminal.page_count);
                    put64(payload[8..16], terminal.byte_count);
                    put64(payload[16..24], terminal.record_count);
                    put32(payload[24..28], if (complete) 0 else @intFromEnum(capture.failure(self.session) catch .invalid_state));
                    try self.writeFrame(.terminal, complete, self.pages_written, &payload);
                    self.records_written = terminal.record_count;
                    try self.event(.before_sync);
                    try self.charge();
                    try self.file.sync(t.io);
                    self.file_sync_completed = true;
                    try self.charge();
                    if ((try self.file.stat(t.io)).size != self.bytes_written) return error.FileSizeMismatch;
                    return;
                },
            }
        }
    }

    fn writeFrame(self: *Spool, kind: transport.Kind, complete: bool, ordinal: u64, payload: []const u8) !void {
        const remaining = max_file_bytes - self.bytes_written;
        if (frame_bytes > remaining or payload.len > remaining - frame_bytes) return error.ByteBudget;
        var header: [frame_bytes]u8 = @splat(0);
        @memcpy(header[0..4], "RCF3");
        put32(header[4..8], format_version);
        put64(header[8..16], self.session.descriptor.incarnation);
        put64(header[16..24], self.session.descriptor.interval_id);
        put64(header[24..32], ordinal);
        put32(header[32..36], @intCast(payload.len));
        header[36] = if (kind == .data) 1 else 2;
        header[37] = @intFromBool(complete);
        put64(header[40..48], self.session.descriptor.event_limit);
        put64(header[48..56], max_file_bytes);
        @memcpy(header[56..88], &self.final_digest);
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update(header[0..88]);
        hash.update(payload);
        var digest: [32]u8 = undefined;
        hash.final(&digest);
        @memcpy(header[88..120], &digest);
        try self.writeAll(&header);
        try self.writeAll(payload);
        self.final_digest = digest;
    }

    fn writeAll(self: *Spool, bytes: []const u8) !void {
        var offset: usize = 0;
        while (offset < bytes.len) {
            try self.charge();
            try self.event(.before_write);
            const pending = bytes[offset..];
            const action: WriteAction = if (self.options.testing_hooks) |hooks|
                if (hooks.before_write) |callback| callback(hooks.context, self.bytes_written, pending.len) else .normal
            else
                .normal;
            const count = switch (action) {
                .normal, .write_then_fail => pending.len,
                .short, .write_prefix_then_fail => |n| @min(n, pending.len),
                .zero => 0,
                .fail => return error.InjectedWriteFailure,
            };
            // Exactly one real positional write. On error its side effects are
            // uncertain; never retry it or infer confirmation from file length.
            const written = self.file.writePositional(t.io, &.{pending[0..count]}, self.bytes_written) catch return error.UncertainWrite;
            if (written > count) return error.UncertainWrite;
            switch (action) {
                .write_then_fail, .write_prefix_then_fail => return error.UncertainWrite,
                else => {},
            }
            if (written == 0) return error.ZeroWrite;
            self.bytes_written += @intCast(written);
            self.confirmed_bytes.store(self.bytes_written, .release);
            offset += written;
        }
    }
};

/// Streaming immutable-file reader. It never has a duration-sized index and
/// never constructs a runtime owner. All pages and the terminal must be read
/// before a caller can claim complete byte preflight. It borrows Spool's file;
/// the host must not mutate or close that file while a Reader exists.
pub const Reader = struct {
    file: std.Io.File,
    descriptor: capture.Descriptor,
    expected_bytes: u64,
    expected_pages: u64,
    expected_records: u64,
    expected_digest: [32]u8,
    offset: u64 = 0,
    pages_read: u64 = 0,
    payload_bytes: u64 = 0,
    terminal_record_count: u64 = 0,
    // Every requested byte of canonical parser input is charged before IO.
    // This is independent of the file's declared lengths and page counts.
    work_remaining: u64 = max_work_steps,
    previous_digest: [32]u8 = @splat(0),
    finished: bool = false,

    pub fn init(spool: *const Spool) !Reader {
        if (!spool.joined.load(.acquire) or spool.state.load(.acquire) != .complete or !spool.file_sync_completed or
            (try capture.failure(spool.session)) != .none) return error.IncompleteSpool;
        if (spool.bytes_written < frame_bytes + terminal_bytes or spool.bytes_written > max_file_bytes or
            (try spool.file.stat(t.io)).size != spool.bytes_written) return error.InvalidEvidence;
        return .{
            .file = spool.file,
            .descriptor = spool.session.descriptor,
            .expected_bytes = spool.bytes_written,
            .expected_pages = spool.pages_written,
            .expected_records = spool.records_written,
            .expected_digest = spool.final_digest,
        };
    }

    /// The returned payload aliases scratch and expires on its next mutation.
    /// Null means the successful final terminal and exact EOF were validated.
    pub fn nextPage(self: *Reader, scratch: []u8) !?[]const u8 {
        if (self.finished) return null;
        if (self.offset > self.expected_bytes or frame_bytes > self.expected_bytes - self.offset) return error.InvalidEvidence;
        var header: [frame_bytes]u8 = undefined;
        try self.readExact(&header);
        if (!std.mem.eql(u8, header[0..4], "RCF3") or get32(header[4..8]) != format_version or
            get64(header[8..16]) != self.descriptor.incarnation or get64(header[16..24]) != self.descriptor.interval_id or
            get64(header[24..32]) != self.pages_read or header[38] != 0 or header[39] != 0 or
            get64(header[40..48]) != self.descriptor.event_limit or get64(header[48..56]) != max_file_bytes or
            !std.mem.eql(u8, header[56..88], &self.previous_digest)) return error.InvalidEvidence;
        const length: usize = get32(header[32..36]);
        const kind = header[36];
        if (kind != 1 and kind != 2) return error.InvalidEvidence;
        if ((kind == 1 and (length == 0 or length > page_bytes or header[37] != 0)) or
            (kind == 2 and (length != terminal_bytes or header[37] != 1))) return error.InvalidEvidence;
        if (length > scratch.len) return error.ScratchTooSmall;
        const payload = scratch[0..length];
        try self.readExact(payload);
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update(header[0..88]);
        hash.update(payload);
        var digest: [32]u8 = undefined;
        hash.final(&digest);
        if (!std.mem.eql(u8, header[88..120], &digest)) return error.InvalidEvidence;
        self.previous_digest = digest;
        if (kind == 1) {
            if (self.pages_read >= self.expected_pages or self.payload_bytes > max_file_bytes - length) return error.InvalidEvidence;
            self.pages_read += 1;
            self.payload_bytes += @intCast(length);
            return payload;
        }
        if (get64(payload[0..8]) != self.pages_read or get64(payload[8..16]) != self.payload_bytes or
            get64(payload[16..24]) != self.expected_records or get32(payload[24..28]) != 0 or get32(payload[28..32]) != 0 or
            self.pages_read != self.expected_pages or self.offset != self.expected_bytes or
            !std.mem.eql(u8, &digest, &self.expected_digest) or (try self.file.stat(t.io)).size != self.expected_bytes)
            return error.InvalidEvidence;
        self.terminal_record_count = get64(payload[16..24]);
        self.finished = true;
        return null;
    }

    fn readExact(self: *Reader, bytes: []u8) !void {
        if (self.offset > self.expected_bytes or bytes.len > self.expected_bytes - self.offset) return error.InvalidEvidence;
        if (bytes.len > self.work_remaining) return error.ParserWorkBudget;
        self.work_remaining -= @intCast(bytes.len);
        if ((try self.file.readPositionalAll(t.io, bytes, self.offset)) != bytes.len) return error.InvalidEvidence;
        self.offset += @intCast(bytes.len);
    }
};

pub const fixed_spool_bytes = @sizeOf(Spool) + @sizeOf(transport.Pool);
pub const reader_state_bytes = @sizeOf(Reader);
pub const reader_scratch_bytes = page_bytes;

fn put64(out: *[8]u8, value: u64) void {
    std.mem.writeInt(u64, out, value, .little);
}
fn put32(out: *[4]u8, value: u32) void {
    std.mem.writeInt(u32, out, value, .little);
}
fn get64(in: *const [8]u8) u64 {
    return std.mem.readInt(u64, in, .little);
}
fn get32(in: *const [4]u8) u32 {
    return std.mem.readInt(u32, in, .little);
}

fn appendTest(spool: *Spool, bytes: []const u8) !void {
    const reservation = try spool.reserveRecord(bytes.len);
    @memcpy(try spool.writable(reservation), bytes);
    try spool.commitRecord(reservation, bytes.len);
}

pub fn scenario1() !void {
    var pinned: capture.PinFailureAtomic = .{};
    const spool = try Spool.create(try pinned.initExclusive(3301));
    defer spool.deinit();
    try appendTest(spool, "first record");
    try spool.seal();
    try appendTest(spool, "second record");
    try spool.finish(true);
    try t.expect(spool.snapshot().joined and spool.snapshot().writer_returned);
    try t.expectEqual(@as(u64, 2), spool.pages_written);
    var reader = try Reader.init(spool);
    var scratch: [64]u8 = undefined;
    try t.expectEqualStrings("first record", (try reader.nextPage(&scratch)).?);
    try t.expectEqualStrings("second record", (try reader.nextPage(&scratch)).?);
    try t.expectEqual(@as(?[]const u8, null), try reader.nextPage(&scratch));
    try t.expect(reader.finished);
    try t.expectEqual(@as(u64, 2), reader.terminal_record_count);
}

pub fn scenario2() !void {
    var pinned: capture.PinFailureAtomic = .{};
    const spool = try Spool.create(try pinned.initExclusive(3302));
    defer spool.deinit();
    try appendTest(spool, "original");
    try spool.finish(true);
    var scratch: [64]u8 = undefined;
    var reader = try Reader.init(spool);
    try spool.file.writePositionalAll(t.io, "X", frame_bytes);
    try t.expectError(error.InvalidEvidence, reader.nextPage(&scratch));
    // Physically remove one final byte after constructing a reader. Neither an
    // existing reader nor fresh preflight may accept the resulting trailer.
    try spool.file.writePositionalAll(t.io, "o", frame_bytes);
    reader = try Reader.init(spool);
    try spool.file.setLength(t.io, spool.bytes_written - 1);
    _ = try reader.nextPage(&scratch);
    try t.expectError(error.InvalidEvidence, reader.nextPage(&scratch));
    try t.expectError(error.InvalidEvidence, Reader.init(spool));
}

pub fn scenario3() !void {
    var pinned: capture.PinFailureAtomic = .{};
    const spool = try Spool.create(try pinned.initExclusive(3303));
    defer spool.deinit();
    try appendTest(spool, "terminal lifetime");
    try spool.publishTerminal(true);
    const began = std.Io.Clock.awake.now(t.io);
    while (!spool.snapshot().terminal_accepted) {
        if (began.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 5 * std.time.ns_per_s)
            return error.WriterBarrierTimeout;
        std.Thread.yield() catch {};
    }
    const accepted = spool.snapshot();
    try t.expect(!accepted.handed_off and !accepted.joined and !accepted.writer_returned);
    try t.expectEqual(capture.Failure.none, accepted.failure);
    try t.expectError(error.ProducerOpen, spool.pool.completion());
    try t.expectError(error.ProducerOpen, spool.pool.retire());
    try t.expectError(error.IncompleteSpool, Reader.init(spool));
    try spool.finish(true);
    try t.expect(spool.snapshot().handed_off and spool.snapshot().writer_returned and spool.snapshot().joined);
}

pub fn scenario4() !void {
    var pinned: capture.PinFailureAtomic = .{};
    const spool = try Spool.create(try pinned.initExclusive(3304));
    defer spool.deinit();
    try appendTest(spool, "bounded parser");
    try spool.finish(true);
    var scratch: [64]u8 = undefined;
    var reader = try Reader.init(spool);
    // Deterministic budget cut: no IO or payload decoding follows exhaustion.
    reader.work_remaining = frame_bytes - 1;
    try t.expectError(error.ParserWorkBudget, reader.nextPage(&scratch));
    try t.expectEqual(@as(u64, 0), reader.offset);
    reader = try Reader.init(spool);
    var oversized: [4]u8 = undefined;
    put32(&oversized, page_bytes + 1);
    try spool.file.writePositionalAll(t.io, &oversized, 32);
    try t.expectError(error.InvalidEvidence, reader.nextPage(&scratch));
    try t.expectEqual(@as(u64, frame_bytes), reader.offset);
}

pub fn scenario5() !void {
    var pinned: capture.PinFailureAtomic = .{};
    // Even an empty spool needs a terminal header, payload, sync and stat. No
    // producer operations are raced against this deliberately tiny budget.
    const spool = try Spool.createWithOptions(try pinned.initExclusive(3305), .{ .work_steps = 1 });
    defer spool.deinit();
    try t.expectError(error.CaptureFailed, spool.finish(true));
    try t.expectEqual(@as(?anyerror, error.WorkBudget), spool.writer_error);
    try t.expectEqual(@as(u64, 1), spool.snapshot().steps_used);
    try t.expect(spool.snapshot().failure != .none and spool.snapshot().writer_returned and spool.snapshot().joined);
    try t.expectError(error.IncompleteSpool, Reader.init(spool));
}

const Fault = struct {
    action: WriteAction,
    fn before(raw: *anyopaque, _: u64, _: usize) WriteAction {
        const self: *Fault = @ptrCast(@alignCast(raw));
        return self.action;
    }
};

pub fn scenario6() !void {
    inline for (.{ WriteAction{ .short = 7 }, WriteAction.zero, WriteAction.fail, WriteAction.write_then_fail, WriteAction{ .write_prefix_then_fail = 3 } }, 0..) |action, i| {
        var pinned: capture.PinFailureAtomic = .{};
        var fault: Fault = .{ .action = action };
        var hooks: TestingHooks = .{ .context = &fault, .before_write = Fault.before };
        const spool = try Spool.createWithOptions(try pinned.initExclusive(3310 + i), .{ .testing_hooks = &hooks });
        defer spool.deinit();
        try appendTest(spool, "bounded real writes");
        if (i == 0) {
            try spool.finish(true);
            try t.expect(spool.snapshot().joined and spool.file_sync_completed);
        } else {
            try t.expectError(error.CaptureFailed, spool.finish(true));
            try t.expect(spool.snapshot().failure != .none and spool.snapshot().joined);
            try t.expectError(error.IncompleteSpool, Reader.init(spool));
            if (i >= 3) try t.expect((try spool.file.stat(t.io)).size > spool.bytes_written);
        }
    }
}

const HeldLease = struct {
    entered: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
    fn onEvent(raw: *anyopaque, which: Event) !void {
        if (which != .lease_acquired) return;
        const self: *HeldLease = @ptrCast(@alignCast(raw));
        if (self.entered.swap(true, .acq_rel)) return;
        while (!self.release.load(.acquire)) std.Thread.yield() catch {};
    }
};

pub fn scenario7() !void {
    var pinned: capture.PinFailureAtomic = .{};
    var held: HeldLease = .{};
    var hooks: TestingHooks = .{ .context = &held, .on_event = HeldLease.onEvent };
    const spool = try Spool.createWithOptions(try pinned.initExclusive(3320), .{ .testing_hooks = &hooks });
    defer spool.deinit();
    defer held.release.store(true, .release);
    try appendTest(spool, "held page");
    try spool.seal();
    while (!held.entered.load(.acquire)) std.Thread.yield() catch {};
    for (0..3) |_| {
        try appendTest(spool, "queued page");
        try spool.seal();
    }
    try t.expectError(error.PoolFull, spool.reserveRecord(1));
    const failed = spool.snapshot();
    try t.expectEqual(capture.Failure.queue_full, failed.failure);
    try t.expect(!failed.joined and !failed.writer_returned);
    try t.expectEqual(@as(usize, 4), failed.maximum_cells_in_use);
    held.release.store(true, .release);
    try t.expectError(error.CaptureFailed, spool.finish(false));
    try t.expect(spool.snapshot().joined and spool.snapshot().writer_returned);
}

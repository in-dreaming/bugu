//! Transport-only tests: no runtime owners, public persistence grammar or IO.
//! Thread barriers constrain ownership deterministically, never disk throughput.
const std = @import("std");
const pages = @import("sme-capture-page-transport");
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const expectError = std.testing.expectError;

fn makePool(incarnation: u64) !*pages.Pool {
    const pool = try std.testing.allocator.create(pages.Pool);
    errdefer std.testing.allocator.destroy(pool);
    pool.initStorageInPlace();
    try pool.initInPlace(incarnation);
    return pool;
}

fn append(pool: *pages.Pool, length: usize, value: u8) !pages.Reservation {
    const reservation = try pool.reserveRecord(length);
    @memset(try pool.writable(reservation), value);
    try pool.commitRecord(reservation, length);
    return reservation;
}

fn verify(pool: *pages.Pool, lease: pages.Lease, ordinal: u64, length: usize, value: u8) !void {
    try equal(pages.Kind.data, lease.kind);
    try equal(ordinal, lease.ordinal);
    const bytes = try pool.bytes(lease);
    try equal(length, bytes.len);
    for (bytes) |byte| try equal(value, byte);
}

fn finish(pool: *pages.Pool) !void {
    try pool.publishTerminal(.complete, 0);
    try pool.producerHandoff();
    while (try pool.tryLease()) |lease| try pool.release(lease);
    try pool.markWriterJoined(); // Synchronous consumer already returned.
    try pool.retire();
}

fn wait(event: *std.Io.Event) !void {
    // Timeout is a deadlock guard; success depends only on explicit barriers.
    try event.waitTimeout(std.testing.io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } });
}

test "capture pages exactly four fixed 64KiB cells and one-shot pinned initialization" {
    try equal(@as(usize, 4), pages.data_cell_count);
    try equal(@as(usize, 65536), pages.page_bytes);
    try equal(@as(usize, 262144), pages.data_bytes);
    try equal(@sizeOf(pages.Pool), pages.Pool.requiredBytes());
    try expect(@sizeOf(pages.Pool) > pages.data_bytes);
    try expect(@sizeOf(pages.Pool) < pages.data_bytes + 4096);
    const pool = try std.testing.allocator.create(pages.Pool);
    defer std.testing.allocator.destroy(pool);
    pool.initStorageInPlace();
    try expectError(error.InvalidIdentity, pool.initInPlace(0));
    try pool.initInPlace(1);
    try expectError(error.InvalidState, pool.initInPlace(2));
    try equal(@as(usize, 0), pool.maximumCellsInUse());
    try expect((try pool.tryLease()) == null);
    try expect((try pool.terminalSnapshot()) == null);
    try expectError(error.InvalidState, pool.producerHandoff());
    try finish(pool);
    try expectError(error.InvalidState, pool.initInPlace(3));
    try expectError(error.InvalidState, pool.tryLease());
}

test "capture pages direct records coalesce and oversized next record seals atomically" {
    const pool = try makePool(2);
    defer std.testing.allocator.destroy(pool);
    try expectError(error.InvalidRecordSize, pool.reserveRecord(0));
    try expectError(error.RecordTooLarge, pool.reserveRecord(pages.page_bytes + 1));
    try pool.seal();
    try expect((try pool.tryLease()) == null);
    _ = try append(pool, 17, 0x11);
    _ = try append(pool, pages.page_bytes - 18, 0x22);
    try expect((try pool.tryLease()) == null);
    const next = try pool.reserveRecord(2); // Publishes the preceding 65535 bytes.
    const first = (try pool.tryLease()).?;
    try equal(@as(u64, 0), first.ordinal);
    const first_bytes = try pool.bytes(first);
    try equal(pages.page_bytes - 1, first_bytes.len);
    for (first_bytes[0..17]) |byte| try equal(@as(u8, 0x11), byte);
    for (first_bytes[17..]) |byte| try equal(@as(u8, 0x22), byte);
    const writable = try pool.writable(next);
    writable[0] = 0x33;
    writable[1] = 0x44;
    try pool.commitRecord(next, 2);
    try pool.seal();
    try expectError(error.LeaseOutstanding, pool.tryLease());
    try pool.release(first);
    const second = (try pool.tryLease()).?;
    try equal(@as(u64, 1), second.ordinal);
    try std.testing.expectEqualSlices(u8, &.{ 0x33, 0x44 }, try pool.bytes(second));
    try pool.release(second);
    try pool.publishTerminal(.complete, 0);
    const terminal = (try pool.terminalSnapshot()).?;
    try equal(@as(u64, 2), terminal.page_count);
    try equal(@as(u64, pages.page_bytes + 1), terminal.byte_count);
    try equal(@as(u64, 3), terminal.record_count);
    try pool.producerHandoff();
    try pool.release((try pool.tryLease()).?);
    try pool.markWriterJoined();
    try pool.retire();
}

test "capture pages partial and stale reservations cannot expose an uncommitted tail" {
    const pool = try makePool(3);
    defer std.testing.allocator.destroy(pool);
    const first = try append(pool, 31, 0x35);
    try expectError(error.StaleReservation, pool.commitRecord(first, 31));
    try expectError(error.StaleReservation, pool.writable(first));
    const pending = try pool.reserveRecord(101);
    @memset(try pool.writable(pending), 0x77);
    try expectError(error.ReservationOutstanding, pool.reserveRecord(1));
    try expectError(error.ReservationOutstanding, pool.seal());
    try expectError(error.ReservationOutstanding, pool.publishTerminal(.complete, 0));
    try expectError(error.PartialCommit, pool.commitRecord(pending, 100));
    try expectError(error.PartialCommit, pool.commitRecord(pending, 102));
    var forged = pending;
    forged.length += 1;
    try expectError(error.StaleReservation, pool.writable(forged));
    forged = pending;
    forged.offset += 1;
    try expectError(error.StaleReservation, pool.commitRecord(forged, forged.length));
    forged = pending;
    forged.reservation_generation += 1;
    try expectError(error.StaleReservation, pool.writable(forged));
    try expect((try pool.tryLease()) == null);
    try pool.publishTerminal(.failed, 7);
    try expectError(error.StaleReservation, pool.commitRecord(pending, 101));
    try expectError(error.StaleReservation, pool.writable(pending));
    try expectError(error.ProducerClosed, pool.reserveRecord(1));
    const prefix = (try pool.tryLease()).?;
    try verify(pool, prefix, 0, 31, 0x35);
    try pool.release(prefix);
    const terminal_lease = (try pool.tryLease()).?;
    const terminal = try pool.terminalValue(terminal_lease);
    try equal(pages.Outcome.failed, terminal.outcome);
    try equal(@as(u64, 31), terminal.byte_count);
    try equal(@as(u64, 1), terminal.record_count);
    try expectError(error.StaleLease, pool.bytes(terminal_lease));
    try pool.release(terminal_lease);
    try pool.producerHandoff();
    try pool.markWriterJoined();
    try pool.retire();
}

test "capture pages failure cancels an empty filling cell without inventing a data page" {
    const pool = try makePool(4);
    defer std.testing.allocator.destroy(pool);
    const pending = try pool.reserveRecord(pages.page_bytes);
    @memset(try pool.writable(pending), 0xee);
    try pool.publishTerminal(.failed, 1);
    try equal(@as(u64, 0), (try pool.terminalSnapshot()).?.page_count);
    const terminal_lease = (try pool.tryLease()).?;
    try equal(pages.Kind.terminal, terminal_lease.kind);
    try equal(@as(u64, 0), (try pool.terminalValue(terminal_lease)).byte_count);
    try pool.release(terminal_lease);
    try pool.producerHandoff();
    try pool.markWriterJoined();
    try pool.retire();
}

test "capture pages terminal receipt is distinct from producer handoff and actual writer join" {
    const pool = try makePool(5);
    defer std.testing.allocator.destroy(pool);
    try expectError(error.InvalidTerminal, pool.publishTerminal(.failed, 0));
    try expectError(error.InvalidTerminal, pool.publishTerminal(.complete, 9));
    try pool.publishTerminal(.complete, 0);
    try expect(!pool.producerClosed());
    try expect((try pool.terminalSnapshot()) != null);
    try expectError(error.ProducerOpen, pool.completion());
    try expectError(error.ProducerOpen, pool.markWriterJoined());
    const lease = (try pool.tryLease()).?;
    try equal(pages.Kind.terminal, lease.kind);
    try expectError(error.ProducerOpen, pool.completion());
    try pool.release(lease);
    try expectError(error.StaleLease, pool.release(lease));
    try expectError(error.ProducerOpen, pool.completion());
    try expectError(error.ProducerOpen, pool.retire());
    try pool.producerHandoff();
    try expect(pool.producerClosed());
    try equal(pages.Outcome.complete, (try pool.completion()).outcome);
    try expectError(error.ProducerClosed, pool.producerHandoff());
    try expectError(error.ProducerClosed, pool.publishTerminal(.failed, 99));
    try expectError(error.WriterNotJoined, pool.retire());
    try pool.markWriterJoined(); // No writer thread was started in this test.
    try expectError(error.InvalidState, pool.markWriterJoined());
    try pool.retire();
    try expectError(error.InvalidState, pool.release(lease));
}

test "capture pages joined writer declaration does not retire outstanding leases or queued data" {
    const pool = try makePool(6);
    defer std.testing.allocator.destroy(pool);
    _ = try append(pool, 91, 0x61);
    try pool.seal();
    _ = try append(pool, 93, 0x62);
    try pool.publishTerminal(.failed, 8);
    try pool.producerHandoff();
    const first = (try pool.tryLease()).?;
    // Synchronous writer has returned holding its lease. Host takes over only
    // after that return; the joined assertion alone cannot reclaim the lease.
    try pool.markWriterJoined();
    try expectError(error.InUse, pool.retire());
    try verify(pool, first, 0, 91, 0x61);
    try pool.release(first);
    try expectError(error.InUse, pool.retire());
    const second = (try pool.tryLease()).?;
    try verify(pool, second, 1, 93, 0x62);
    try pool.release(second);
    try expectError(error.InUse, pool.retire());
    const terminal = (try pool.tryLease()).?;
    try expectError(error.InUse, pool.retire());
    try pool.release(terminal);
    try pool.retire();
}

test "capture pages reused cells reject late duplicate and rebound leases without corrupting data" {
    const pool = try makePool(7);
    defer std.testing.allocator.destroy(pool);
    const other = try makePool(7); // Same capture ID still has distinct identity.
    defer std.testing.allocator.destroy(other);
    var old: ?pages.Lease = null;
    for (0..37) |ordinal| {
        _ = try append(pool, 513, @intCast(ordinal));
        try pool.seal();
        const lease = (try pool.tryLease()).?;
        try verify(pool, lease, @intCast(ordinal), 513, @intCast(ordinal));
        if (old) |stale| {
            try expectError(error.StaleLease, pool.release(stale));
            try expectError(error.StaleLease, pool.bytes(stale));
        }
        var forged = lease;
        forged.cell_generation += 1;
        try expectError(error.StaleLease, pool.release(forged));
        forged = lease;
        forged.ordinal += 1;
        try expectError(error.StaleLease, pool.bytes(forged));
        forged = lease;
        forged.cell_index = pages.data_cell_count + 17;
        try expectError(error.StaleLease, pool.release(forged));
        forged = lease;
        forged.capture_incarnation += 1;
        try expectError(error.StaleLease, pool.release(forged));
        try expectError(error.StaleLease, other.release(lease));
        try verify(pool, lease, @intCast(ordinal), 513, @intCast(ordinal));
        try pool.release(lease);
        try expectError(error.StaleLease, pool.release(lease));
        if (old == null) old = lease;
    }
    try finish(pool);
    try finish(other);
}

test "capture pages reservation identity binds pool and incarnation before mutation" {
    const pool = try makePool(8);
    defer std.testing.allocator.destroy(pool);
    const other = try makePool(8);
    defer std.testing.allocator.destroy(other);
    const reservation = try pool.reserveRecord(1);
    const other_reservation = try other.reserveRecord(1);
    try expectError(error.StaleReservation, other.writable(reservation));
    try expectError(error.StaleReservation, pool.commitRecord(other_reservation, 1));
    var forged = reservation;
    forged.pool_generation += 1;
    try expectError(error.StaleReservation, pool.writable(forged));
    forged = reservation;
    forged.capture_incarnation += 1;
    try expectError(error.StaleReservation, pool.writable(forged));
    (try pool.writable(reservation))[0] = 3;
    (try other.writable(other_reservation))[0] = 4;
    try pool.commitRecord(reservation, 1);
    try other.commitRecord(other_reservation, 1);
    try finish(pool);
    try finish(other);
}

test "capture pages checked ordinal reservation cell and byte counters never wrap" {
    // Deliberate quiescent white-box fault injection into producer-owned counters.
    // No production accessor permits resetting counters during capture.
    for (0..5) |fault| {
        const pool = try makePool(10 + @as(u64, @intCast(fault)));
        defer std.testing.allocator.destroy(pool);
        switch (fault) {
            0 => pool.producer_next_page = std.math.maxInt(u64),
            1 => pool.producer_next_reservation = std.math.maxInt(u64),
            2 => pool.cells[0].generation = std.math.maxInt(u64),
            3 => pool.producer_bytes = std.math.maxInt(u64),
            4 => pool.producer_records = std.math.maxInt(u64),
            else => unreachable,
        }
        try expectError(error.CounterOverflow, pool.reserveRecord(1));
        try equal(@as(usize, 0), pool.maximumCellsInUse());
        // Even checked counter exhaustion cannot consume terminal storage.
        try pool.publishTerminal(.failed, 0xff);
        try equal(pages.Outcome.failed, (try pool.terminalSnapshot()).?.outcome);
        try pool.producerHandoff();
        // White-box logical ordinal injection stands for earlier consumed data.
        if (fault == 0) pool.consumer_next_page = std.math.maxInt(u64);
        const terminal = (try pool.tryLease()).?;
        try equal(pages.Kind.terminal, terminal.kind);
        try pool.release(terminal);
        try pool.markWriterJoined();
        try pool.retire();
    }
}

test "capture pages real SPSC held writer saturates four cells then safely acknowledges after failure" {
    const pool = try makePool(20);
    defer std.testing.allocator.destroy(pool);
    _ = try append(pool, pages.page_bytes, 0x80);
    try pool.seal();
    const Roles = struct {
        pool: *pages.Pool,
        lease_ready: std.Io.Event = .unset,
        release_data: std.Io.Event = .unset,
        terminal_drained: std.Io.Event = .unset,
        return_allowed: std.Io.Event = .unset,
        result: ?anyerror = null, // Host reads only after actual join.

        fn run(self: *@This()) void {
            defer self.lease_ready.set(std.testing.io);
            defer self.terminal_drained.set(std.testing.io);
            self.exercise() catch |err| {
                self.result = err;
            };
        }

        fn exercise(self: *@This()) !void {
            const held = (try self.pool.tryLease()).?;
            try verify(self.pool, held, 0, pages.page_bytes, 0x80);
            const original = try self.pool.bytes(held);
            const address = @intFromPtr(original.ptr);
            const hash = std.hash.Wyhash.hash(0, original);
            self.lease_ready.set(std.testing.io);
            try wait(&self.release_data);
            // Producer filled the other three cells and published failure. The
            // exact same borrowed page is retained, with no hidden fifth cell.
            const retained = try self.pool.bytes(held);
            try equal(address, @intFromPtr(retained.ptr));
            try equal(hash, std.hash.Wyhash.hash(0, retained));
            try verify(self.pool, held, 0, pages.page_bytes, 0x80);
            try expectError(error.LeaseOutstanding, self.pool.tryLease());
            const snapshot = (try self.pool.terminalSnapshot()).?;
            try equal(pages.Outcome.failed, snapshot.outcome);
            try equal(@as(u64, 4), snapshot.page_count);
            try equal(@as(u64, pages.data_bytes), snapshot.byte_count);
            try self.pool.release(held); // Deliberately late, after failure.
            try expectError(error.StaleLease, self.pool.release(held));
            for (1..pages.data_cell_count) |ordinal| {
                const lease = (try self.pool.tryLease()).?;
                try verify(self.pool, lease, @intCast(ordinal), pages.page_bytes, @intCast(0x80 + ordinal));
                try expectError(error.StaleLease, self.pool.release(held));
                try self.pool.release(lease);
            }
            const terminal_lease = (try self.pool.tryLease()).?;
            try equal(pages.Kind.terminal, terminal_lease.kind);
            try equal(@as(u64, 4), terminal_lease.ordinal);
            try equal(@as(u32, 42), (try self.pool.terminalValue(terminal_lease)).reason);
            try expectError(error.ProducerOpen, self.pool.completion());
            try self.pool.release(terminal_lease);
            try expect((try self.pool.tryLease()) == null);
            try expectError(error.ProducerOpen, self.pool.completion());
            self.terminal_drained.set(std.testing.io);
            // Even after receipt of the terminal, this writer is still live.
            try wait(&self.return_allowed);
        }
    };
    var roles: Roles = .{ .pool = pool };
    const thread = try std.Thread.spawn(.{}, Roles.run, .{&roles});
    var joined = false;
    defer if (!joined) {
        roles.release_data.set(std.testing.io);
        roles.return_allowed.set(std.testing.io);
        thread.join();
    };
    try wait(&roles.lease_ready);
    for (1..pages.data_cell_count - 1) |ordinal| {
        _ = try append(pool, pages.page_bytes, @intCast(0x80 + ordinal));
        try pool.seal();
    }
    const last = try pool.reserveRecord(pages.page_bytes);
    // Occupancy is deterministic here: one held, two ready, one filling.
    try equal(@as(usize, 4), pool.maximumCellsInUse());
    @memset(try pool.writable(last), 0x83);
    try pool.commitRecord(last, pages.page_bytes);
    // reserve publishes the fourth page and cannot reclaim the writer's first.
    try expectError(error.PoolFull, pool.reserveRecord(1));
    try pool.publishTerminal(.failed, 42);
    try equal(@as(u64, 4), (try pool.terminalSnapshot()).?.page_count);
    try expectError(error.ProducerOpen, pool.retire());
    roles.release_data.set(std.testing.io);
    try wait(&roles.terminal_drained);
    try expectError(error.ProducerOpen, pool.completion());
    try pool.producerHandoff();
    try equal(pages.Outcome.failed, (try pool.completion()).outcome);
    try expectError(error.WriterNotJoined, pool.retire());
    roles.return_allowed.set(std.testing.io);
    thread.join();
    joined = true;
    if (roles.result) |err| return err;
    try pool.markWriterJoined();
    try pool.retire();
}

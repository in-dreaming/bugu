//! Real background-file-writer lifecycle and deterministic two-role barriers.
//! No backend fields are forged and no test sink certifies fabricated bytes.
const f = @import("async_chunk_writer_fixture.zig");
const std = f.std;
const output = f.output;
const r = f.r;
const c = f.c;
const t = f.t;
const a = f.a;
const io = f.io;

const Running = struct {
    session: output.Session = .{},
    identity: ?output.Identity = null,
    handed_off: bool = false,
    joined: bool = false,

    fn start(self: *Running, dir: std.Io.Dir, h: *f.Harness, options: output.Options) !void {
        try self.startUsing(io, dir, h, options);
    }
    fn startUsing(wrapped_self: *Running, wrapped_io: std.Io, dir: std.Io.Dir, h: *f.Harness, options: output.Options) !void {
        wrapped_self.identity = try wrapped_self.session.start(wrapped_io, dir, "published", h.storage, h.scratch, options);
    }
    fn handoff(self: *Running) !void {
        try self.session.handoffProducerClosed(self.identity.?, null);
        self.handed_off = true;
    }
    fn join(self: *Running) !output.Result {
        const result = try self.session.waitJoin(self.identity.?);
        self.joined = true;
        return result;
    }
    fn deinit(self: *Running) void {
        const identity = self.identity orelse return;
        if (self.joined) return;
        _ = self.session.cancel(identity) catch unreachable;
        // Cancellation does not release outstanding setup. Keep every borrowed
        // resource alive until startup actually resolves, even during cleanup.
        self.session.waitReady(identity) catch |err| switch (err) {
            error.StartupFailed => {},
            else => unreachable,
        };
        if (!self.handed_off) {
            _ = self.session.producerService(identity) catch unreachable;
            self.handoff() catch unreachable;
        }
        _ = self.join() catch unreachable;
    }
};
fn failed(result: output.Result, storage: *r.Storage) !void {
    try t.expect(result.failure != null and result.published == null and result.original_pcm == null);
    try t.expect(!result.publication.payload_published);
    try t.expect(result.cleanup_error == null);
    try t.expect(storage.status().incomplete);
    try f.reclaimed(storage);
}

// This test executes terminal acknowledgement before HOST handoff. The narrower
// READY-before-Storage.closed instruction window remains a static observation;
// production Storage metadata is never changed to manufacture that ordering.
test "async writer accepts terminal before handoff but cannot certify or join it" {
    var h = try f.Harness.init();
    defer h.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var probe: f.Probe = .{};
    var hooks = probe.hooks();
    var run: Running = .{};
    defer run.deinit();
    try run.start(tmp.dir, &h, .{ .limits = f.limits, .testing_hooks = &hooks });
    try run.session.waitReady(run.identity.?);
    try t.expectEqual(.ready, try run.session.startup(run.identity.?));
    try t.expectError(error.ProducerNotClosed, run.session.handoffProducerClosed(run.identity.?, null));
    try t.expectError(error.ProducerHandoffRequired, run.session.tryJoin(run.identity.?));
    try h.sealed();
    try f.wait(&probe.terminal_seen);
    try t.expect(h.storage.status().terminal_acknowledged);
    try t.expect(!h.storage.status().incomplete);
    const pending = try run.session.status(run.identity.?);
    try t.expect(pending.terminal_accepted and !pending.producer_handed_off and !pending.worker_finished);
    try t.expectEqual(output.State.awaiting_producer, pending.state);
    try t.expectEqual(@as(usize, 0), probe.commit_count.load(.acquire));
    try f.absent(tmp.dir, "published");
    try t.expectError(error.ProducerHandoffRequired, run.session.waitJoin(run.identity.?));
    try run.handoff();
    const result = try run.join();
    try t.expect(result.failure == null and result.published != null and result.cleanup_error == null);
    try t.expect(result.file_sync_completed and result.publication.payload_published);
    try t.expectEqualDeep(run.identity.?, result.identity);
    const framing = try f.framing(tmp.dir, "published/" ++ output.file_name);
    try t.expectEqual(@as(u64, 2), framing.total_inputs);
    try t.expectEqual(framing.total_bytes, result.accepted.?.total_bytes);
    try t.expectEqualDeep(framing.terminal_hash, result.accepted.?.terminal_hash);
    try t.expectEqual(@as(usize, 1), probe.terminal_count.load(.acquire));
    try t.expectEqual(@as(usize, 1), probe.commit_count.load(.acquire));
    try t.expectError(error.AlreadyJoined, run.session.tryJoin(run.identity.?));
    try t.expectError(error.AlreadyJoined, run.session.waitJoin(run.identity.?));
    try f.reclaimed(h.storage);
}

test "async writer real short and zero writes preserve exact bounded file bytes" {
    for ([_]f.Mode{ .short_writes, .zero_then_short }) |mode| {
        var h = try f.Harness.init();
        defer h.deinit();
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var probe: f.Probe = .{ .mode = mode };
        var hooks = probe.hooks();
        var run: Running = .{};
        defer run.deinit();
        try run.start(tmp.dir, &h, .{ .limits = .{ .max_steps = 100_000, .bytes_per_step = 31 }, .testing_hooks = &hooks });
        try run.session.waitReady(run.identity.?);
        try h.sealed();
        try run.handoff();
        const result = try run.join();
        try t.expect(result.failure == null and result.published != null);
        try t.expect(probe.writes.load(.acquire) > 5);
        try t.expect(probe.max_offered.load(.acquire) <= 31);
        const framing = try f.framing(tmp.dir, "published/" ++ output.file_name);
        try t.expectEqual(framing.total_bytes, result.accepted.?.total_bytes);
        try f.reclaimed(h.storage);
    }
}

test "async writer startup failure retains its token and worker until producer reconciliation and handoff" {
    var h = try f.Harness.init();
    defer h.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var probe: f.Probe = .{ .startup_failure = true };
    var hooks = probe.hooks();
    var run: Running = .{};
    defer run.deinit();
    try run.start(tmp.dir, &h, .{ .limits = f.limits, .testing_hooks = &hooks });
    try t.expectError(error.StartupFailed, run.session.waitReady(run.identity.?));
    try t.expectEqual(.failed, try run.session.startup(run.identity.?));
    try t.expect(h.storage.exporter_ever_attached and h.storage.exporter_attached.load(.acquire));
    try t.expect(h.storage.status().incomplete);
    try t.expect(!h.storage.status().producer_closed);
    try t.expectError(error.InUse, h.storage.deinit());
    try t.expectError(error.ProducerHandoffRequired, run.session.tryJoin(run.identity.?));
    const reconciled = try run.session.producerService(run.identity.?);
    try t.expect(reconciled.producer_closed and reconciled.incomplete);
    try run.handoff();
    const result = try run.join();
    try t.expectEqual(error.InjectedStartupFailure, result.failure.?);
    try failed(result, h.storage);
    try f.absent(tmp.dir, "published");
}

test "async writer uncertain partial and complete-looking writes never publish" {
    for ([_]f.Mode{ .fail_first, .partial_data, .all_data, .all_terminal }) |mode| {
        var h = try f.Harness.init();
        defer h.deinit();
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var probe: f.Probe = .{ .mode = mode };
        var hooks = probe.hooks();
        var run: Running = .{};
        defer run.deinit();
        try run.start(tmp.dir, &h, .{ .limits = f.limits, .testing_hooks = &hooks });
        try run.session.waitReady(run.identity.?);
        try h.sealed();
        try run.handoff();
        const result = try run.join();
        try failed(result, h.storage);
        try t.expect(result.accepted == null and !result.file_sync_completed);
        try t.expect(!h.storage.status().terminal_acknowledged);
        try t.expectEqual(@as(usize, 0), probe.commit_count.load(.acquire));
        try f.absent(tmp.dir, "published");
    }
}

test "async writer finite zero-write budget fails without an unbounded retry" {
    var h = try f.Harness.init();
    defer h.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var gate: f.Gate = .{ .event = .ready };
    defer gate.open();
    var probe: f.Probe = .{ .mode = .zero_forever, .gate = &gate };
    var hooks = probe.hooks();
    var run: Running = .{};
    defer run.deinit();
    // First hold setup after its real private file exists, so idle scheduling
    // cannot consume this intentionally tiny deterministic budget.
    try run.start(tmp.dir, &h, .{ .limits = .{ .max_steps = 8, .bytes_per_step = 64 }, .testing_hooks = &hooks });
    defer gate.open();
    try f.wait(&gate.entered);
    try h.sealed();
    try run.handoff();
    gate.open();
    const result = try run.join();
    try failed(result, h.storage);
    try t.expectEqual(error.ExportWorkLimit, result.failure.?);
    try t.expectEqual(@as(usize, 8), probe.writes.load(.acquire));
    try f.absent(tmp.dir, "published");
}

test "async writer cancellation before sync during sync and before commit denies publication" {
    for ([_]output.Event{ .before_sync, .after_sync, .before_commit }) |point| {
        var h = try f.Harness.init();
        defer h.deinit();
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var gate: f.Gate = .{ .event = point };
        var probe: f.Probe = .{ .gate = &gate };
        var hooks = probe.hooks();
        var run: Running = .{};
        defer run.deinit();
        defer gate.open();
        try run.start(tmp.dir, &h, .{ .limits = f.limits, .testing_hooks = &hooks });
        try run.session.waitReady(run.identity.?);
        try h.sealed();
        try run.handoff();
        try f.wait(&gate.entered);
        try t.expectEqual(.accepted, try run.session.cancel(run.identity.?));
        try t.expectEqual(.already_cancelled, try run.session.cancel(run.identity.?));
        try t.expect(try run.session.tryJoin(run.identity.?) == null);
        try t.expect(h.storage.exporter_attached.load(.acquire));
        gate.open();
        const result = try run.join();
        try failed(result, h.storage);
        try t.expectEqual(@as(usize, 0), probe.commit_count.load(.acquire));
        try f.absent(tmp.dir, "published");
    }
}

test "async writer cancellation after commit claim is too late and actual no-replace rename decides result" {
    for ([_]bool{ false, true }) |collision| {
        var h = try f.Harness.init();
        defer h.deinit();
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var gate: f.Gate = .{ .event = .commit_entered };
        var probe: f.Probe = .{ .gate = &gate };
        var hooks = probe.hooks();
        var run: Running = .{};
        defer run.deinit();
        defer gate.open();
        try run.start(tmp.dir, &h, .{ .limits = f.limits, .testing_hooks = &hooks });
        try run.session.waitReady(run.identity.?);
        try h.sealed();
        try run.handoff();
        try f.wait(&gate.entered);
        try t.expectEqual(.too_late, try run.session.cancel(run.identity.?));
        try t.expect(try run.session.tryJoin(run.identity.?) == null);
        try f.absent(tmp.dir, "published");
        if (collision) {
            try tmp.dir.createDir(io, "published", .default_dir);
            try tmp.dir.writeFile(io, .{ .sub_path = "published/foreign", .data = "preserve the new destination" });
        }
        gate.open();
        const result = try run.join();
        if (collision) {
            try failed(result, h.storage);
            try t.expectEqual(error.PathAlreadyExists, result.failure.?);
            try t.expectEqual(.too_late, try run.session.cancel(run.identity.?));
            try f.absent(tmp.dir, "published/" ++ output.file_name);
            const bytes = try tmp.dir.readFileAlloc(io, "published/foreign", a, .limited(128));
            defer a.free(bytes);
            try t.expectEqualStrings("preserve the new destination", bytes);
        } else {
            try t.expect(result.failure == null and result.published != null);
            try t.expect(result.publication.payload_published);
            _ = try f.framing(tmp.dir, "published/" ++ output.file_name);
            try f.reclaimed(h.storage);
        }
    }
}

const JoinRole = struct {
    session: *output.Session,
    identity: output.Identity,
    entered: std.Io.Event = .unset,
    done: std.atomic.Value(bool) = .init(false),
    result: ?output.Result = null,
    failure: ?anyerror = null,
    fn run(self: *JoinRole) void {
        self.entered.set(io);
        self.result = self.session.waitJoin(self.identity) catch |err| failure: {
            self.failure = err;
            break :failure null;
        };
        self.done.store(true, .release);
    }
};
test "async writer shutdown retains lease and memory until the outstanding file I O callback returns" {
    var h = try f.Harness.init();
    defer h.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var gate: f.Gate = .{ .event = .before_write };
    var physical: PhysicalIo = .{ .mode = .block_write, .gate = &gate };
    active_physical = &physical;
    defer active_physical = null;
    var vtable = physicalVtable();
    const wrapped: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
    var run: Running = .{};
    defer run.deinit();
    defer gate.open();
    try run.startUsing(wrapped, tmp.dir, &h, .{ .limits = f.limits });
    try run.session.waitReady(run.identity.?);
    try t.expectEqual(r.CaptureResult.retained, h.storage.appendInput(f.step(0, .begin), f.frontier(0)));
    try t.expectEqual(r.CaptureResult.retained, h.storage.flush());
    try f.wait(&gate.entered);
    try t.expectEqual(.leased, h.storage.cells[0].state.load(.acquire));
    try t.expectEqual(.accepted, try run.session.cancel(run.identity.?));
    const reconciled = try run.session.producerService(run.identity.?);
    try t.expect(reconciled.incomplete and reconciled.producer_closed);
    const pending = try run.session.status(run.identity.?);
    try t.expectEqual(output.State.incomplete, pending.state);
    try t.expect(!pending.worker_finished and pending.cancel_requested);
    try run.handoff();
    try t.expect(try run.session.tryJoin(run.identity.?) == null);
    try t.expectError(error.InUse, h.storage.deinit());
    var join: JoinRole = .{ .session = &run.session, .identity = run.identity.? };
    const thread = try std.Thread.spawn(.{}, JoinRole.run, .{&join});
    var joined_thread = false;
    defer if (!joined_thread) {
        gate.open();
        thread.join();
        run.joined = true;
    };
    try f.wait(&join.entered);
    // The held worker has not returned; no amount of cancellation may make a
    // join, buffer reclamation, or file cleanup finish before this exact return.
    try t.expect(!gate.returned.load(.acquire));
    try t.expect(!join.done.load(.acquire));
    try t.expect(h.storage.exporter_attached.load(.acquire));
    try t.expectEqual(.leased, h.storage.cells[0].state.load(.acquire));
    gate.open();
    thread.join();
    joined_thread = true;
    run.joined = true;
    if (join.failure) |err| return err;
    try t.expect(gate.returned.load(.acquire) and join.done.load(.acquire));
    try failed(join.result.?, h.storage);
    try f.absent(tmp.dir, "published");
}

// std.testing runs these cases serially. This interposes real std.Io operations,
// preserving the original userdata/vtable for every actual underlying syscall.
// These barriers prove outstanding std.Io callback lifetimes, not a kernel-hung
// syscall, device latency, or a timeout-based transfer of ownership.
const PhysicalMode = enum { block_write, block_data_return, block_sync, fail_sync, terminal_all_then_error };
const PhysicalIo = struct {
    mode: PhysicalMode,
    gate: ?*f.Gate = null,
    calls: usize = 0, // Writer-only until joined, or protected by its barrier.
    root: ?std.Io.Dir = null,
    raw_successful_terminal_observed: bool = false,
    physical_bytes: u64 = 0,
    payload_immutable: bool = false,
};
var active_physical: ?*PhysicalIo = null;
fn physicalCreate(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.CreateFileOptions) std.Io.File.OpenError!std.Io.File {
    const file = try io.vtable.dirCreateFile(userdata, dir, path, options);
    if (std.mem.eql(u8, path, output.file_name)) active_physical.?.root = dir;
    return file;
}
fn holdPhysical(gate: *f.Gate) !void {
    gate.entered.set(io);
    try f.wait(&gate.release);
    gate.returned.store(true, .release);
}
fn physicalWrite(userdata: ?*anyopaque, file: std.Io.File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) std.Io.File.WritePositionalError!usize {
    const self = active_physical.?;
    self.calls += 1;
    if (self.mode == .block_write and self.calls == 1) holdPhysical(self.gate.?) catch return error.Unexpected;
    if (self.mode == .block_data_return and self.calls == 3) {
        if (header.len != 0 or data.len != 1 or splat != 1) return error.Unexpected;
        var before: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(data[0], &before, .{});
        // The exact original payload reaches the private file before this I/O
        // callback is held. Its accepted byte count has not reached writeStep.
        try file.writePositionalAll(io, data[0], offset);
        self.physical_bytes = offset + @as(u64, @intCast(data[0].len));
        holdPhysical(self.gate.?) catch return error.Unexpected;
        var after: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(data[0], &after, .{});
        if (!std.mem.eql(u8, &before, &after)) return error.Unexpected;
        self.payload_immutable = true;
        return data[0].len;
    }
    if (self.mode == .terminal_all_then_error and self.calls == 5) {
        if (header.len != 0 or data.len != 1 or splat != 1) return error.Unexpected;
        try file.writePositionalAll(io, data[0], offset);
        self.physical_bytes = offset + @as(u64, @intCast(data[0].len));
        // Inspect the actual complete-looking private file before returning the
        // uncertain result. Framing success is intentionally NOT an export ack.
        _ = f.framing(self.root.?, output.file_name) catch return error.Unexpected;
        self.raw_successful_terminal_observed = true;
        return error.InputOutput;
    }
    const n = try io.vtable.fileWritePositional(userdata, file, header, data, splat, offset);
    self.physical_bytes = offset + @as(u64, @intCast(n));
    return n;
}
fn physicalSync(userdata: ?*anyopaque, file: std.Io.File) std.Io.File.SyncError!void {
    const self = active_physical.?;
    if (self.mode == .block_sync) holdPhysical(self.gate.?) catch return error.Unexpected;
    if (self.mode == .fail_sync) return error.InputOutput;
    try io.vtable.fileSync(userdata, file);
}
fn physicalVtable() std.Io.VTable {
    var vtable = io.vtable.*;
    vtable.dirCreateFile = physicalCreate;
    vtable.fileWritePositional = physicalWrite;
    vtable.fileSync = physicalSync;
    return vtable;
}

test "async writer physical full-terminal write followed by I O error never accepts raw EOF as completion" {
    var h = try f.Harness.init();
    defer h.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var physical: PhysicalIo = .{ .mode = .terminal_all_then_error };
    active_physical = &physical;
    defer active_physical = null;
    var vtable = physicalVtable();
    const wrapped: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
    var run: Running = .{};
    defer run.deinit();
    try run.startUsing(wrapped, tmp.dir, &h, .{ .limits = f.limits });
    try run.session.waitReady(run.identity.?);
    try h.sealed();
    try run.handoff();
    const result = try run.join();
    try failed(result, h.storage);
    try t.expect(physical.raw_successful_terminal_observed);
    try t.expect(physical.physical_bytes > result.confirmed_file_bytes);
    try t.expectEqual(error.InputOutput, result.write_error.?);
    try t.expect(result.accepted == null and !result.file_sync_completed);
    try t.expect(!h.storage.status().terminal_acknowledged);
    try f.absent(tmp.dir, "published");
}

test "async writer accepted cancellation during outstanding file sync and real sync errors remain incomplete" {
    for ([_]PhysicalMode{ .block_sync, .fail_sync }) |mode| {
        var h = try f.Harness.init();
        defer h.deinit();
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var gate: f.Gate = .{ .event = .before_sync };
        var physical: PhysicalIo = .{ .mode = mode, .gate = &gate };
        active_physical = &physical;
        defer active_physical = null;
        var vtable = physicalVtable();
        const wrapped: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
        var run: Running = .{};
        defer run.deinit();
        defer gate.open();
        try run.startUsing(wrapped, tmp.dir, &h, .{ .limits = f.limits });
        try run.session.waitReady(run.identity.?);
        try h.sealed();
        try run.handoff();
        if (mode == .block_sync) {
            try f.wait(&gate.entered);
            try t.expectEqual(.accepted, try run.session.cancel(run.identity.?));
            try t.expect(try run.session.tryJoin(run.identity.?) == null);
            try t.expect(!(try run.session.status(run.identity.?)).worker_finished);
            try t.expectError(error.InUse, h.storage.deinit());
            gate.open();
        }
        const result = try run.join();
        try failed(result, h.storage);
        try t.expect(result.accepted != null);
        try t.expectEqual(mode == .block_sync, result.file_sync_completed);
        if (mode == .fail_sync) try t.expectEqual(error.InputOutput, result.failure.?);
        try f.absent(tmp.dir, "published");
    }
}

test "async writer stale identities double handoff copied handles and session reuse are rejected" {
    var h = try f.Harness.init();
    defer h.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var gate: f.Gate = .{ .event = .ready };
    var probe: f.Probe = .{ .gate = &gate };
    var hooks = probe.hooks();
    var run: Running = .{};
    defer run.deinit();
    defer gate.open();
    try run.start(tmp.dir, &h, .{ .limits = f.limits, .testing_hooks = &hooks });
    try f.wait(&gate.entered);
    for (0..7) |part| {
        var stale = run.identity.?;
        switch (part) {
            0 => stale.session_address +%= 1,
            1 => stale.session_generation +%= 1,
            2 => stale.storage_address +%= 1,
            3 => stale.storage_id +%= 1,
            4 => stale.incarnation +%= 1,
            5 => stale.storage_generation +%= 1,
            6 => stale.recording_id[0] ^= 1,
            else => unreachable,
        }
        try t.expectError(error.StaleSession, run.session.startup(stale));
        try t.expectError(error.StaleSession, run.session.waitReady(stale));
        try t.expectError(error.StaleSession, run.session.status(stale));
        try t.expectError(error.StaleSession, run.session.cancel(stale));
        try t.expectError(error.StaleSession, run.session.producerService(stale));
        try t.expectError(error.StaleSession, run.session.handoffProducerClosed(stale, null));
        try t.expectError(error.StaleSession, run.session.tryJoin(stale));
        try t.expectError(error.StaleSession, run.session.waitJoin(stale));
    }
    const copied = run.session;
    try t.expectError(error.StaleSession, copied.status(run.identity.?));
    try t.expectError(error.AlreadyStarted, run.session.start(io, tmp.dir, "again", h.storage, h.scratch, .{ .limits = f.limits }));
    var other: output.Session = .{};
    try t.expectError(error.InUse, other.start(io, tmp.dir, "other", h.storage, h.scratch, .{ .limits = f.limits }));
    try h.sealed();
    try run.handoff();
    try t.expectError(error.ProducerAlreadyHandedOff, run.session.handoffProducerClosed(run.identity.?, null));
    try t.expectError(error.ProducerAlreadyHandedOff, run.session.producerService(run.identity.?));
    gate.open();
    const result = try run.join();
    try t.expect(result.failure == null and result.published != null);
    try t.expectError(error.AlreadyStarted, run.session.start(io, tmp.dir, "again", h.storage, h.scratch, .{ .limits = f.limits }));
    try t.expectError(error.InvalidState, h.storage.init(try f.preamble(), 417, 3));
    try t.expectError(error.AlreadyJoined, run.session.waitJoin(run.identity.?));
    try f.reclaimed(h.storage);
}

test "async writer consumed setup failures retain a joinable identity and preserve preexisting destinations" {
    for ([_]bool{ false, true }) |collision| {
        var h = try f.Harness.init();
        defer h.deinit();
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        if (collision) try tmp.dir.writeFile(io, .{ .sub_path = "published", .data = "original destination" });
        var run: Running = .{};
        defer run.deinit();
        try run.start(tmp.dir, &h, .{ .limits = .{ .max_steps = if (collision) 1000 else 0, .bytes_per_step = 8192 } });
        try t.expectError(error.StartupFailed, run.session.waitReady(run.identity.?));
        try t.expectError(error.ProducerHandoffRequired, run.session.tryJoin(run.identity.?));
        const status = try run.session.producerService(run.identity.?);
        try t.expect(status.incomplete and status.producer_closed);
        try run.handoff();
        const result = try run.join();
        try failed(result, h.storage);
        try t.expectEqual(if (collision) error.PathAlreadyExists else error.InvalidLimits, result.failure.?);
        try t.expect(result.accepted == null and !result.file_sync_completed);
        if (collision) {
            const bytes = try tmp.dir.readFileAlloc(io, "published", a, .limited(128));
            defer a.free(bytes);
            try t.expectEqualStrings("original destination", bytes);
        } else try f.absent(tmp.dir, "published");
    }
}

test "async writer late genuine data acknowledgement after producer failure cannot heal or publish recording" {
    var h = try f.Harness.init();
    defer h.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var gate: f.Gate = .{ .event = .before_write };
    var physical: PhysicalIo = .{ .mode = .block_data_return, .gate = &gate };
    active_physical = &physical;
    defer active_physical = null;
    var vtable = physicalVtable();
    const wrapped: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
    var run: Running = .{};
    defer run.deinit();
    defer gate.open();
    try run.startUsing(wrapped, tmp.dir, &h, .{ .limits = f.limits });
    try run.session.waitReady(run.identity.?);
    try t.expectEqual(r.CaptureResult.retained, h.storage.appendInput(f.step(0, .begin), f.frontier(0)));
    try t.expectEqual(r.CaptureResult.retained, h.storage.flush());
    try f.wait(&gate.entered);
    const in_flight = try run.session.status(run.identity.?);
    try t.expectEqual(@as(u64, c.preamble_bytes + c.frame_header_bytes), in_flight.confirmed_file_bytes);
    try t.expect(physical.physical_bytes > in_flight.confirmed_file_bytes);
    try t.expectEqual(.leased, h.storage.cells[0].state.load(.acquire));
    try t.expectEqual(.accepted, try run.session.cancel(run.identity.?));
    const failed_status = try run.session.producerService(run.identity.?);
    try t.expect(failed_status.producer_closed and failed_status.incomplete);
    try t.expectEqual(c.TerminalReason.export_failed, failed_status.reason);
    try run.handoff();
    try t.expect(try run.session.tryJoin(run.identity.?) == null);
    try t.expectError(error.InUse, h.storage.deinit());
    gate.open();
    const result = try run.join();
    try failed(result, h.storage);
    try t.expectEqual(error.Cancelled, result.failure.?);
    try t.expectEqual(@as(usize, 3), physical.calls);
    try t.expect(physical.payload_immutable);
    try t.expectEqual(physical.physical_bytes, result.confirmed_file_bytes);
    // Read only AFTER real worker join. ack advances stream_offset; abandoning
    // or discarding a lease does not. This proves the late genuine data ack ran.
    try t.expectEqual(physical.physical_bytes, run.session.exporter.?.stream_offset);
    try t.expect(run.session.exporter.?.preamble_accepted);
    try t.expectEqual(c.TerminalReason.export_failed, h.storage.status().reason);
    try t.expect(h.storage.status().incomplete and !h.storage.status().terminal_acknowledged);
    try t.expect(result.accepted == null and result.published == null and result.original_pcm == null);
    try f.absent(tmp.dir, "published");
}

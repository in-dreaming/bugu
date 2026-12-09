//! Public causal host export tests. Sink tests use real files; a physical EOF
//! never supplies the acknowledgement that an uncertain syscall withheld.
const std = @import("std");
const sink = @import("sme-author-confirmed-file-sink");
const t = std.testing;
const io = t.io;

test "confirmed sink rejects noncontiguous writes before touching the file" {
    var directory = t.tmpDir(.{});
    defer directory.cleanup();
    const file = try directory.dir.createFile(io, "staging", .{ .exclusive = true });
    defer file.close(io);
    var failure: ?anyerror = null;
    try t.expect(sink.write(io, file, 1, 0, "abc", .normal, &failure) == .failed);
    try t.expectEqual(@as(u64, 0), (try file.stat(io)).size);
    try t.expect(failure == null);
}

test "confirmed sink reports only actual bounded positive short writes" {
    var directory = t.tmpDir(.{});
    defer directory.cleanup();
    const file = try directory.dir.createFile(io, "staging", .{ .exclusive = true });
    defer file.close(io);
    var failure: ?anyerror = null;
    const first = sink.write(io, file, 0, 0, "abcdef", .{ .short = 2 }, &failure);
    try t.expect(first == .written);
    try t.expectEqual(@as(usize, 2), first.written);
    try t.expectEqual(@as(u64, 2), (try file.stat(io)).size);
    const second = sink.write(io, file, 2, 2, "cdef", .normal, &failure);
    try t.expect(second == .written);
    try t.expectEqual(@as(usize, 4), second.written);
    try t.expect(failure == null);
    try file.sync(io);
}

test "confirmed sink complete physical write with lost acknowledgement stays uncertain" {
    var directory = t.tmpDir(.{});
    defer directory.cleanup();
    const file = try directory.dir.createFile(io, "staging", .{ .exclusive = true });
    defer file.close(io);
    var failure: ?anyerror = null;
    const result = sink.write(io, file, 0, 0, "complete-looking-terminal", .write_then_fail, &failure);
    try t.expect(result == .uncertain);
    try t.expectEqual(error.InjectedUncertainWrite, failure.?);
    try t.expectEqual(@as(u64, "complete-looking-terminal".len), (try file.stat(io)).size);
    // Deliberately do not retry, inspect content to infer acknowledgement, or
    // convert a successful sync into an accepted completion.
    try file.sync(io);
    try t.expect(result == .uncertain);
}

test "confirmed sink prefix write with lost acknowledgement stays uncertain" {
    var directory = t.tmpDir(.{});
    defer directory.cleanup();
    const file = try directory.dir.createFile(io, "staging", .{ .exclusive = true });
    defer file.close(io);
    var failure: ?anyerror = null;
    try t.expect(sink.write(io, file, 0, 0, "abcdef", .{ .write_prefix_then_fail = 3 }, &failure) == .uncertain);
    try t.expectEqual(error.InjectedUncertainWrite, failure.?);
    try t.expectEqual(@as(u64, 3), (try file.stat(io)).size);
}

test "confirmed sink would block and failure never acknowledge bytes" {
    var directory = t.tmpDir(.{});
    defer directory.cleanup();
    const file = try directory.dir.createFile(io, "staging", .{ .exclusive = true });
    defer file.close(io);
    var failure: ?anyerror = null;
    try t.expect(sink.write(io, file, 0, 0, "abc", .zero, &failure) == .would_block);
    try t.expect(failure == null);
    try t.expect(sink.write(io, file, 0, 0, "abc", .fail, &failure) == .failed);
    try t.expectEqual(error.InjectedWriteFailure, failure.?);
    try t.expectEqual(@as(u64, 0), (try file.stat(io)).size);
}

const output = @import("sme-author-causal-recording-export");
const capture = @import("bugu_audio").music.CausalRecordingV1;
const f = capture.Format;

// Synthetic envelope fixture only: these tests qualify transport/host IO, not
// runtime causal recording or replay. Runtime tests use genuine Session.begin.
pub fn header() f.Header {
    var h = std.mem.zeroes(f.Header);
    h.magic = "SMECAU01".*;
    h.version = 1;
    h.recording_profile = 5;
    h.session = .{ .incarnation = 11, .interval_id = 13 };
    h.limits = .{};
    h.identity = .{ .compiler_version = 1, .algorithm_version = 1, .bank_content_hash = @splat(1), .bank_profile = 19, .seed = 23, .initial_state_hash = @splat(2), .sample_rate = 48000, .quantum_frames = 256, .bank_major = 1, .bank_minor = 0, .bank_build_id = 29, .generation = 31, .capacity_profile_hash = @splat(3), .source_set_hash = @splat(4), .service_profile_hash = @splat(5), .context = 37 };
    h.bindings.frontier = .{ .incarnation = 41, .generation = 1, .owner_identity = 43, .interval_id = 13 };
    h.bindings.acceptance = .{ .incarnation = 47, .generation = 1, .owner_identity = 43, .interval_id = 13 };
    h.bindings.readiness = .{ .incarnation = 53, .generation = 1, .owner_identity = 43, .interval_id = 13 };
    h.bindings.render = .{ .incarnation = 59, .generation = 1, .owner_identity = 61, .interval_id = 13 };
    const r = &h.bindings.render_manifest;
    r.interval_id = 13;
    r.renderer_identity = 61;
    r.control_frontier = h.bindings.frontier;
    r.stream_acceptance = h.bindings.acceptance;
    r.music_handle_incarnation = 1;
    r.music_context = 37;
    r.sample_rate = 48000;
    r.channels = 2;
    r.asset_generation = 31;
    const q = &h.bindings.readiness_manifest;
    q.interval_id = 13;
    q.renderer_identity = 61;
    q.control_frontier = h.bindings.frontier;
    q.stream_acceptance = h.bindings.acceptance;
    q.render_incarnation = 59;
    q.render_generation = 1;
    q.music_handle_incarnation = 1;
    q.music_context = 37;
    q.asset_generation = 31;
    q.bank_hash = @splat(1);
    q.profile_hash = @splat(5);
    return h;
}
fn terminals(h: f.Header) [4]f.Record {
    var a = std.mem.zeroes(f.frontier.Terminal);
    a.incarnation = h.bindings.frontier.incarnation;
    a.generation = 1;
    a.owner_identity = 43;
    a.interval_id = 13;
    a.reason = .owner_boundary;
    var b = std.mem.zeroes(f.acceptance.Terminal);
    b.incarnation = h.bindings.acceptance.incarnation;
    b.generation = 1;
    b.owner_identity = 43;
    b.interval_id = 13;
    b.reason = .owner_boundary;
    var c = std.mem.zeroes(f.readiness.Terminal);
    c.incarnation = h.bindings.readiness.incarnation;
    c.generation = 1;
    c.manifest = h.bindings.readiness_manifest;
    var d = std.mem.zeroes(f.render.Terminal);
    d.incarnation = h.bindings.render.incarnation;
    d.generation = 1;
    d.manifest = h.bindings.render_manifest;
    d.reason = .host_quiescent;
    return .{ .{ .frontier_terminal = a }, .{ .acceptance_terminal = b }, .{ .readiness_terminal = c }, .{ .render_terminal = d } };
}
fn closurePayload(h: f.Header, destination_bytes: []u8) ![]const u8 {
    var offset: usize = 0;
    for (terminals(h)) |record| offset += (try f.encodeRecord(record, destination_bytes[offset..])).len;
    return destination_bytes[0..offset];
}

const Fixture = struct {
    storage: *capture.Storage,
    fn init() !Fixture {
        const storage = try t.allocator.create(capture.Storage);
        storage.* = .{};
        storage.address = storage;
        storage.header = header();
        try storage.pool.initInPlace(header().session.incarnation);
        return .{ .storage = storage };
    }
    fn append(self: *Fixture, bytes: []const u8) !void {
        const reservation = try self.storage.pool.reserveRecord(bytes.len);
        @memcpy(try self.storage.pool.writable(reservation), bytes);
        try self.storage.pool.commitRecord(reservation, bytes.len);
    }
    fn seal(self: *Fixture) !void {
        var bytes: [64 * 1024]u8 = undefined;
        var payload: [64 * 1024]u8 = undefined;
        const h = self.storage.header.?;
        try self.append(try f.encodeHeader(h, &bytes));
        var chain = try f.Chain.init(h);
        try self.append(try chain.encodePage(try closurePayload(h, &payload), 4, &bytes));
        const terminal = try chain.finish(.{ .digest = f.hashBytes("SME/causal-pcm/v1\x00", "") });
        try self.append(try f.encodeTerminal(terminal, &bytes));
        self.storage.sealed_terminal = terminal;
        try self.storage.pool.publishTerminal(.complete, 0);
        try self.storage.pool.producerHandoff();
    }
    fn deinit(self: *Fixture) void {
        t.allocator.destroy(self.storage);
    }
};
const Probe = struct {
    block_at: ?output.Event = null,
    fail_at: ?output.Event = null,
    action: output.WriteAction = .normal,
    entered: std.Io.Event = .unset,
    release: std.Io.Event = .unset,
    blocked: bool = false,
    joined_seen: bool = false,
    publish_before_join: bool = false,
    fn hooks(self: *Probe) output.TestingHooks {
        return .{ .context = self, .on_event = event, .before_write = beforeWrite };
    }
    fn event(raw: *anyopaque, value: output.Event) !void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        if (value == .writer_joined) self.joined_seen = true;
        if (value == .before_publish and !self.joined_seen) self.publish_before_join = true;
        if (self.fail_at == value) return error.InjectedLifecycleFailure;
        if (self.block_at == value and !self.blocked) {
            self.blocked = true;
            self.entered.set(io);
            try self.release.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } });
        }
    }
    fn beforeWrite(raw: *anyopaque, _: u64, _: usize) output.WriteAction {
        const self: *Probe = @ptrCast(@alignCast(raw));
        return self.action;
    }
    fn wait(self: *Probe) !void {
        try self.entered.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(30), .clock = .awake } });
    }
};
fn absent(dir: std.Io.Dir, name: []const u8) !void {
    if (dir.statFile(io, name, .{ .follow_symlinks = false })) |_| return error.UnexpectedPublication else |err| try t.expectEqual(error.FileNotFound, err);
}
fn reclaimed(storage: *capture.Storage) !void {
    try t.expect(storage.export_joined.load(.acquire));
    try t.expect((try storage.pool.tryLease()) == null);
    try storage.pool.retire();
}

test "causal export joins real writer before fresh no-replace publication" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var directory = t.tmpDir(.{});
    defer directory.cleanup();
    var probe: Probe = .{ .block_at = .writer_returned };
    var hooks = probe.hooks();
    var writer: output.Session = .{};
    try writer.start(io, directory.dir, fixture.storage, .{ .testing_hooks = &hooks });
    defer cleanupWriter(&writer, fixture.storage);
    defer probe.release.set(io);
    try writer.waitReady();
    try t.expectError(error.ProducerHandoffRequired, writer.finishAndPublish("saved"));
    try fixture.seal();
    try probe.wait();
    try absent(directory.dir, "saved");
    try t.expect(!(try writer.status()).writer_joined);
    probe.release.set(io);
    const result = try writer.finishAndPublish("saved");
    try t.expect(result.failure == null and result.published and result.writer_joined);
    try t.expect(result.staging_synced and result.copied_file_synced and result.pcm_file_synced);
    try t.expect(!probe.publish_before_join and probe.joined_seen);
    const published = try directory.dir.openDir(io, "saved", .{});
    defer published.close(io);
    try t.expectEqual(fixture.storage.sealed_terminal.?.file_bytes, (try published.statFile(io, output.file_name, .{})).size);
    try t.expectEqual(@as(u64, f.pcm_proof_bytes), (try published.statFile(io, output.pcm_file_name, .{})).size);
    try t.expect(result.cleanup_error == null and result.staging_cleanup == .removed);
    try reclaimed(fixture.storage);
}

test "causal export existing destination stays intact after real writer join" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var directory = t.tmpDir(.{});
    defer directory.cleanup();
    try directory.dir.createDir(io, "saved", .default_dir);
    var writer: output.Session = .{};
    try writer.start(io, directory.dir, fixture.storage, .{});
    defer cleanupWriter(&writer, fixture.storage);
    try writer.waitReady();
    try fixture.seal();
    const result = try writer.finishAndPublish("saved");
    try t.expectEqual(error.PathAlreadyExists, result.failure.?);
    try t.expect(result.writer_joined and !result.published and result.cleanup_error == null);
    try t.expectEqual(.directory, (try directory.dir.statFile(io, "saved", .{})).kind);
    try reclaimed(fixture.storage);
}

test "causal export uncertain physical write cannot publish" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var directory = t.tmpDir(.{});
    defer directory.cleanup();
    var probe: Probe = .{ .action = .write_then_fail };
    var hooks = probe.hooks();
    var writer: output.Session = .{};
    try writer.start(io, directory.dir, fixture.storage, .{ .testing_hooks = &hooks });
    defer cleanupWriter(&writer, fixture.storage);
    defer probe.release.set(io);
    try writer.waitReady();
    try fixture.seal();
    const result = try writer.finishAndPublish("saved");
    try t.expectEqual(error.InjectedUncertainWrite, result.failure.?);
    try t.expect(result.writer_joined and !result.published and result.confirmed_file_bytes == 0);
    try t.expect(fixture.storage.recordingFailure() != .none);
    try absent(directory.dir, "saved");
    try reclaimed(fixture.storage);
}

test "causal export sync failure after terminal acknowledgement remains incomplete" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var directory = t.tmpDir(.{});
    defer directory.cleanup();
    var vtable = io.vtable.*;
    vtable.fileSync = failPhysicalSync;
    const failing_io: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
    var writer: output.Session = .{};
    try writer.start(failing_io, directory.dir, fixture.storage, .{});
    defer cleanupWriter(&writer, fixture.storage);
    try writer.waitReady();
    try fixture.seal();
    const result = try writer.finishAndPublish("saved");
    try t.expectEqual(error.InputOutput, result.failure.?);
    try t.expect(result.terminal_acknowledged and !result.staging_synced and !result.published);
    try absent(directory.dir, "saved");
    try reclaimed(fixture.storage);
}

test "causal export cancellation wins over a late physical acknowledgement" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var directory = t.tmpDir(.{});
    defer directory.cleanup();
    var probe: Probe = .{ .block_at = .before_write };
    var hooks = probe.hooks();
    var writer: output.Session = .{};
    try writer.start(io, directory.dir, fixture.storage, .{ .testing_hooks = &hooks });
    defer cleanupWriter(&writer, fixture.storage);
    defer probe.release.set(io);
    try writer.waitReady();
    try fixture.seal();
    try probe.wait();
    try t.expectEqual(.accepted, try writer.cancel());
    probe.release.set(io);
    const result = try writer.finishAndPublish("saved");
    try t.expectEqual(error.Cancelled, result.failure.?);
    try t.expect(result.confirmed_file_bytes > 0 and !result.terminal_acknowledged and !result.published);
    try t.expectEqual(.already_cancelled, try writer.cancel());
    try absent(directory.dir, "saved");
    try reclaimed(fixture.storage);
}

test "causal export independent terminal failure cannot be repaired by bytes" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var directory = t.tmpDir(.{});
    defer directory.cleanup();
    var writer: output.Session = .{};
    try writer.start(io, directory.dir, fixture.storage, .{});
    defer cleanupWriter(&writer, fixture.storage);
    try writer.waitReady();
    try fixture.append("complete-looking-but-not-certified");
    try fixture.storage.pool.publishTerminal(.failed, 1);
    try fixture.storage.pool.producerHandoff();
    const result = try writer.finishAndPublish("saved");
    try t.expect(result.failure != null and !result.terminal_acknowledged and !result.published);
    try absent(directory.dir, "saved");
    try reclaimed(fixture.storage);
}

fn cleanupWriter(writer: *output.Session, storage: *capture.Storage) void {
    if (writer.address == 0 or writer.joined.load(.acquire)) return;
    _ = writer.cancel() catch unreachable;
    if (!storage.pool.producerClosed()) {
        storage.pool.publishTerminal(.failed, 1) catch unreachable;
        storage.pool.producerHandoff() catch unreachable;
    }
    _ = writer.finishAndPublish("never-published-cleanup") catch unreachable;
}

fn failPhysicalSync(_: ?*anyopaque, _: std.Io.File) std.Io.File.SyncError!void {
    return error.InputOutput;
}

test "causal export repeated would block exhausts finite writer work without publication" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var directory = t.tmpDir(.{});
    defer directory.cleanup();
    var probe: Probe = .{ .block_at = .ready, .action = .zero };
    var hooks = probe.hooks();
    var writer: output.Session = .{};
    try writer.start(io, directory.dir, fixture.storage, .{ .limits = .{ .max_steps = 16 }, .idle_sleep_ns = 0, .testing_hooks = &hooks });
    defer cleanupWriter(&writer, fixture.storage);
    defer probe.release.set(io);
    try writer.waitReady();
    try probe.wait();
    try fixture.seal();
    probe.release.set(io);
    const result = try writer.finishAndPublish("saved");
    try t.expectEqual(error.ExportWorkLimit, result.failure.?);
    try t.expectEqual(@as(u64, 16), result.steps_used);
    try t.expectEqual(@as(u64, 0), result.confirmed_file_bytes);
    try t.expect(!result.published and result.writer_joined);
    try t.expect(fixture.storage.recordingFailure() != .none);
    try absent(directory.dir, "saved");
    try reclaimed(fixture.storage);
}

// This is the real host adapter + Pool bound. Continued real engine audio after
// producer-lane overflow is exercised separately in public Session tests.
test "causal export held writer retains exactly four cells and independent failure terminal" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var directory = t.tmpDir(.{});
    defer directory.cleanup();
    var probe: Probe = .{ .block_at = .before_write };
    var hooks = probe.hooks();
    var writer: output.Session = .{};
    try writer.start(io, directory.dir, fixture.storage, .{ .testing_hooks = &hooks });
    defer cleanupWriter(&writer, fixture.storage);
    defer probe.release.set(io);
    try writer.waitReady();
    try fixture.append("a");
    try fixture.storage.pool.seal();
    try probe.wait();
    for (0..3) |_| {
        try fixture.append("b");
        try fixture.storage.pool.seal();
    }
    try t.expectEqual(@as(usize, 4), fixture.storage.pool.maximumCellsInUse());
    try t.expectError(error.PoolFull, fixture.storage.pool.reserveRecord(1));
    fixture.storage.failExport();
    // The terminal has its own bounded cell, even with every data cell held.
    try fixture.storage.pool.publishTerminal(.failed, 1);
    try fixture.storage.pool.producerHandoff();
    try t.expect(!(try writer.status()).writer_joined);
    try absent(directory.dir, "saved");
    probe.release.set(io);
    const result = try writer.finishAndPublish("saved");
    try t.expect(result.failure != null and !result.published and !result.terminal_acknowledged);
    try t.expect(result.writer_joined and result.cleanup_error == null);
    try t.expectEqual(@as(usize, 4), fixture.storage.pool.maximumCellsInUse());
    try reclaimed(fixture.storage);
}

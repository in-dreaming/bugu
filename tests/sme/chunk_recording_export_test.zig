//! Real tmpDir file publication tests. Source-only until coordinator qualification.
const std = @import("std");
const trace = @import("sme-trace");
const output = @import("sme-author-chunk-recording-export");
const r = trace.chunk_recording;
const c = trace.chunks;
const s = trace.schema;
const pcm = trace.chunk_pcm_proof;
const a = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const expectError = std.testing.expectError;
const limits: output.Limits = .{ .max_steps = 100_000, .bytes_per_step = c.max_payload_bytes };

fn preamble() !c.Preamble {
    return c.Preamble.init(c.Identity.fromHeader(.{
        .compiler_version = 1, .algorithm_version = 1,
        .bank_content_hash = @splat(0x11), .profile = 1, .seed = 7,
        .initial_state_hash = @splat(0x22), .sample_rate = 48000, .quantum_frames = 256,
        .bank_major = 1, .bank_minor = 0, .bank_build_id = 1, .generation = 1,
        .capacity_profile_hash = @splat(0x33),
    }), .stream_serial_v1, @splat(0x44));
}
fn frontier(n: u64) r.Frontier {
    return .{ .control_tick = n, .control_frame = n, .render_call_sequence = 0 };
}
fn step(n: u64, kind: s.RuntimeStepKind) s.Input {
    return .{ .position = .{ .control_tick = n, .accepted_control_frame = n, .input_order = 0 }, .payload = .{ .runtime_step = .{
        .profile = .stream_serial_v1, .kind = kind, .context = 1, .render_call_sequence = 0,
        .render_gate = 0, .next_command_sequence = 1, .next_request_id = 1,
    } } };
}
fn input(n: u64) s.Input {
    return .{ .position = .{ .control_tick = n, .accepted_control_frame = n, .input_order = 0 }, .payload = .{ .acoustic = .{
        .context = 1, .parameter = 1, .value_q16 = @intCast(n), .source_version = 1,
    } } };
}
fn schedule(n: u64) s.ScheduleEntry {
    return .{ .event = .{ .kind = .published, .context = 1, .transport_epoch = 1, .asset_generation = 1, .sequence = n, .observed_render_frame = n } };
}
const Harness = struct {
    storage: *r.Storage,
    scratch: *r.Scratch,
    fn init() !Harness {
        const storage = try a.create(r.Storage);
        errdefer a.destroy(storage);
        storage.* = .{};
        try storage.init(try preamble(), 17, 3);
        const scratch = try a.create(r.Scratch);
        return .{ .storage = storage, .scratch = scratch };
    }
    fn sealed(self: *Harness) !void {
        try equal(r.CaptureResult.retained, self.storage.appendInput(step(0, .begin), frontier(0)));
        try equal(r.CaptureResult.retained, self.storage.finish(step(1, .end)));
    }
    fn deinit(self: *Harness) void {
        if (!self.storage.exporter_ever_attached) {
            var exporter = r.Exporter.init(self.storage, self.scratch) catch unreachable;
            exporter.abandonArtifact() catch unreachable;
            self.storage.serviceFailure();
            exporter.discardRemaining() catch unreachable;
            exporter.deinit() catch unreachable;
        }
        self.storage.deinit() catch unreachable;
        a.destroy(self.scratch);
        a.destroy(self.storage);
    }
};
const Drain = struct {
    calls: usize = 0,
    zero_writes_seen: usize = 0,
    repeat_complete: bool = false,
    fn driver(self: *Drain) output.Driver {
        return .{ .context = self, .run = run };
    }
    fn run(context: *anyopaque, session: *output.Session) !void {
        const self: *Drain = @ptrCast(@alignCast(context));
        self.calls += 1;
        while (true) switch (try session.step()) {
            .not_ready => return error.CaptureUnexpectedlyOpen,
            .would_block => self.zero_writes_seen += 1,
            .progress, .frame_accepted => {},
            .complete => {
                if (self.repeat_complete) try equal(output.Progress.complete, try session.step());
                return;
            },
        };
    }
};
fn absent(dir: std.Io.Dir, path: []const u8) !void {
    try expectError(error.FileNotFound, dir.statFile(io, path, .{ .follow_symlinks = false }));
}
fn feed(validator: *c.Validator, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const result = try validator.feed(bytes[offset..]);
        try expect(result.consumed != 0);
        offset += result.consumed;
    }
}
fn framing(dir: std.Io.Dir, path: []const u8) !c.SuccessfulTerminalFraming {
    const file = try dir.openFile(io, path, .{});
    defer file.close(io);
    var payload: [c.max_payload_bytes]u8 = undefined;
    var validator = try c.Validator.init(&payload, .{ .max_total_inputs = 100_000, .max_total_schedule = 100_000, .max_frames = 100_000, .max_total_bytes = 100_000_000 });
    var buffer: [1024]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const n = try file.readPositional(io, &.{&buffer}, offset);
        if (n == 0) break;
        try feed(&validator, buffer[0..n]);
        offset += @intCast(n);
    }
    return validator.finishAtEof();
}
fn emptyPrivateContainer(dir: std.Io.Dir, status: output.Status) !void {
    try expect(status.publication.container_retained);
    try equal(@as(?u16, 0o700), status.publication.container_mode_at_acquisition);
    try equal(.unverified, status.publication.container_location);
    try equal(.removed, status.publication.payload_cleanup);
    try expect(!status.publication.payload_published);
    try expect(status.recording_cleanup_error == null);
    var iterator = dir.iterate();
    var count: usize = 0;
    while (try iterator.next(io)) |entry| {
        try expect(std.mem.startsWith(u8, entry.name, ".sme-import-"));
        const container = try dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false });
        defer container.close(io);
        var children = container.iterate();
        try expect(try children.next(io) == null);
        count += 1;
    }
    try equal(@as(usize, 1), count);
}

test "chunk file publishes real bytes only after its own confirmed terminal and file sync" {
    var h = try Harness.init();
    defer h.deinit();
    try h.sealed();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var drain: Drain = .{ .repeat_complete = true };
    var status: output.Status = .{};
    const result = try output.publish(io, tmp.dir, "published", h.storage, h.scratch, drain.driver(), limits, &status);
    const frame = try framing(tmp.dir, "published/" ++ output.file_name);
    try equal(@as(u64, 2), frame.total_inputs);
    try equal(frame.total_bytes, result.completion.total_bytes);
    try std.testing.expectEqualSlices(u8, &frame.terminal_hash, &result.completion.terminal_hash);
    try expect(status.steps_used >= 5);
    try expect(status.publication.payload_published and status.file_sync_completed and result.file_sync_completed);
    try expect(status.accepted != null and !h.storage.exporter_attached.load(.acquire));
    try expect(!h.storage.status().incomplete);
    try equal(.not_needed, status.publication.payload_cleanup);
}

test "chunk file existing destination is preserved without consuming producer or exporter" {
    var h = try Harness.init();
    defer h.deinit();
    try h.sealed();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const existing = try tmp.dir.createFile(io, "published", .{ .exclusive = true });
    try existing.writeStreamingAll(io, "original destination");
    existing.close(io);
    var drain: Drain = .{};
    var status: output.Status = .{};
    try expectError(error.PathAlreadyExists, output.publish(io, tmp.dir, "published", h.storage, h.scratch, drain.driver(), limits, &status));
    const bytes = try tmp.dir.readFileAlloc(io, "published", a, .limited(128));
    defer a.free(bytes);
    try std.testing.expectEqualStrings("original destination", bytes);
    try equal(@as(usize, 0), drain.calls);
    try expect(!h.storage.exporter_ever_attached and !status.publication.container_retained);
    _ = try output.publish(io, tmp.dir, "another", h.storage, h.scratch, drain.driver(), limits, &status);
}

const Mode = enum { none, short_writes, zero_then_short, before_data, partial_data, all_data, partial_final, all_final, sync_error, late_cancel, publish_race };
const Spy = struct {
    mode: Mode = .none,
    calls: usize = 0,
    failed: bool = false,
    physical_bytes: u64 = 0,
    max_offered_bytes: usize = 0,
    complete_raw_file_observed: bool = false,
    root: ?std.Io.Dir = null,
    storage: ?*r.Storage = null,
    proof_probe: ?*ProofVisibility = null,
};
var spy: Spy = .{}; // std.testing invokes these cases serially.
fn createFile(userdata: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.CreateFileOptions) std.Io.File.OpenError!std.Io.File {
    const file = try io.vtable.dirCreateFile(userdata, dir, path, options);
    if (std.mem.eql(u8, path, output.file_name)) spy.root = dir;
    return file;
}
fn writeAt(userdata: ?*anyopaque, file: std.Io.File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) std.Io.File.WritePositionalError!usize {
    _ = userdata;
    if (header.len != 0 or data.len != 1 or splat != 1) return error.Unexpected;
    spy.calls += 1;
    const bytes = data[0];
    spy.max_offered_bytes = @max(spy.max_offered_bytes, bytes.len);
    if (spy.mode == .zero_then_short and spy.calls == 1) return 0;
    if (spy.mode == .before_data and spy.calls == 3) {
        spy.failed = true;
        return error.InputOutput;
    }
    const at_data = spy.calls == 3 and (spy.mode == .partial_data or spy.mode == .all_data);
    const at_final = spy.calls == 5 and (spy.mode == .partial_final or spy.mode == .all_final);
    if (at_data or at_final) {
        const n = if (spy.mode == .partial_data or spy.mode == .partial_final) bytes.len / 2 else bytes.len;
        try file.writePositionalAll(io, bytes[0..n], offset);
        spy.physical_bytes = offset + @as(u64, @intCast(n));
        spy.failed = true;
        if (spy.mode == .all_final) {
            // Inspect the REAL private file before cleanup, not a copy of the
            // offered bytes. A successful EOF still cannot authorize publishing.
            _ = framing(spy.root.?, output.file_name) catch return error.Unexpected;
            spy.complete_raw_file_observed = true;
        }
        return error.InputOutput;
    }
    const n = if (spy.mode == .short_writes or spy.mode == .zero_then_short) @min(@as(usize, 7), bytes.len) else bytes.len;
    try file.writePositionalAll(io, bytes[0..n], offset);
    spy.physical_bytes = offset + @as(u64, @intCast(n));
    return n;
}
fn syncFile(userdata: ?*anyopaque, file: std.Io.File) std.Io.File.SyncError!void {
    if (spy.proof_probe) |probe| probe.beforeSync() catch return error.Unexpected;
    if (spy.mode == .sync_error) return error.InputOutput;
    try io.vtable.fileSync(userdata, file);
    if (spy.mode == .late_cancel) spy.storage.?.fail(.cancelled_by_host, frontier(1));
}
fn renamePreserve(userdata: ?*anyopaque, old_dir: std.Io.Dir, old_path: []const u8, new_dir: std.Io.Dir, new_path: []const u8) std.Io.Dir.RenamePreserveError!void {
    if (spy.proof_probe) |probe| {
        if (std.mem.eql(u8, old_path, "payload")) probe.beforeCommit() catch return error.Unexpected;
    }
    if (spy.mode == .publish_race and std.mem.eql(u8, old_path, "payload")) {
        new_dir.createDir(io, new_path, .default_dir) catch return error.Unexpected;
        const foreign = new_dir.openDir(io, new_path, .{}) catch return error.Unexpected;
        defer foreign.close(io);
        const sentinel = foreign.createFile(io, "foreign", .{ .exclusive = true }) catch return error.Unexpected;
        defer sentinel.close(io);
        sentinel.writeStreamingAll(io, "preserve foreign destination") catch return error.Unexpected;
    }
    return io.vtable.dirRenamePreserve(userdata, old_dir, old_path, new_dir, new_path);
}
fn testVtable() std.Io.VTable {
    var vtable = io.vtable.*;
    vtable.dirCreateFile = createFile;
    vtable.fileWritePositional = writeAt;
    vtable.fileSync = syncFile;
    vtable.dirRenamePreserve = renamePreserve;
    return vtable;
}

test "chunk file actual short and zero writes preserve offset and bounded progress" {
    for ([_]Mode{ .short_writes, .zero_then_short }) |mode| {
        var h = try Harness.init();
        defer h.deinit();
        try h.sealed();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        spy = .{ .mode = mode };
        var vtable = testVtable();
        const wrapped: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
        var drain: Drain = .{};
        var status: output.Status = .{};
        const result = try output.publish(wrapped, tmp.dir, "published", h.storage, h.scratch, drain.driver(), limits, &status);
        const frame = try framing(tmp.dir, "published/" ++ output.file_name);
        try equal(frame.total_bytes, result.completion.total_bytes);
        try equal(spy.physical_bytes, status.confirmed_file_bytes);
        try expect(status.steps_used > 5);
        try equal(@as(usize, if (mode == .zero_then_short) 1 else 0), drain.zero_writes_seen);
    }
}

test "chunk file data and final write errors clean actual partial or complete-looking files" {
    for ([_]Mode{ .before_data, .partial_data, .all_data, .partial_final, .all_final }) |mode| {
        var h = try Harness.init();
        defer h.deinit();
        try h.sealed();
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        spy = .{ .mode = mode };
        var vtable = testVtable();
        const wrapped: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
        var drain: Drain = .{};
        var status: output.Status = .{};
        try expectError(error.InputOutput, output.publish(wrapped, tmp.dir, "published", h.storage, h.scratch, drain.driver(), limits, &status));
        try expect(spy.failed);
        try equal(mode == .all_final, spy.complete_raw_file_observed);
        if (mode != .before_data) try expect(spy.physical_bytes > status.confirmed_file_bytes);
        try expect(status.accepted == null and !status.file_sync_completed);
        try expect(h.storage.status().incomplete and h.storage.status().export_failed);
        try expect(!h.storage.status().terminal_acknowledged);
        try absent(tmp.dir, "published");
        try emptyPrivateContainer(tmp.dir, status);
    }
}

test "chunk file sync error and late cancellation cannot publish an accepted terminal" {
    for ([_]Mode{ .sync_error, .late_cancel }) |mode| {
        var h = try Harness.init();
        defer h.deinit();
        try h.sealed();
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        spy = .{ .mode = mode, .storage = h.storage };
        var vtable = testVtable();
        const wrapped: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
        var drain: Drain = .{};
        var status: output.Status = .{};
        const expected = if (mode == .sync_error) error.InputOutput else error.ExportFailed;
        try expectError(expected, output.publish(wrapped, tmp.dir, "published", h.storage, h.scratch, drain.driver(), limits, &status));
        try expect(status.accepted != null); // Acceptance is distinct from publication.
        try equal(mode == .late_cancel, status.file_sync_completed);
        try expect(h.storage.status().incomplete);
        try absent(tmp.dir, "published");
        try emptyPrivateContainer(tmp.dir, status);
    }
}

test "chunk file no-replace commit preserves a destination appearing after all writes" {
    var h = try Harness.init();
    defer h.deinit();
    try h.sealed();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    spy = .{ .mode = .publish_race };
    var vtable = testVtable();
    const wrapped: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
    var drain: Drain = .{};
    var status: output.Status = .{};
    try expectError(error.PathAlreadyExists, output.publish(wrapped, tmp.dir, "published", h.storage, h.scratch, drain.driver(), limits, &status));
    try expect(status.accepted != null and status.file_sync_completed);
    try expect(!status.publication.payload_published);
    try equal(.removed, status.publication.payload_cleanup);
    try absent(tmp.dir, "published/" ++ output.file_name);
    const bytes = try tmp.dir.readFileAlloc(io, "published/foreign", a, .limited(128));
    defer a.free(bytes);
    try std.testing.expectEqualStrings("preserve foreign destination", bytes);
}

const EarlyReturn = struct {
    steps: usize,
    fn run(context: *anyopaque, session: *output.Session) !void {
        const self: *EarlyReturn = @ptrCast(@alignCast(context));
        for (0..self.steps) |_| _ = try session.step();
    }
};
test "chunk file callback must finish and cannot bless an unacked or partial export" {
    for ([_]usize{ 0, 1, 4 }) |steps| {
        var h = try Harness.init();
        defer h.deinit();
        try h.sealed();
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var driver: EarlyReturn = .{ .steps = steps };
        var status: output.Status = .{};
        try expectError(error.ExportNotFinished, output.publish(io, tmp.dir, "published", h.storage, h.scratch, .{ .context = &driver, .run = EarlyReturn.run }, limits, &status));
        try expect(status.accepted == null and h.storage.status().incomplete);
        try absent(tmp.dir, "published");
        try emptyPrivateContainer(tmp.dir, status);
    }
}

const Idle = struct {
    seen: usize = 0,
    fn run(context: *anyopaque, session: *output.Session) !void {
        const self: *Idle = @ptrCast(@alignCast(context));
        while (true) {
            try equal(output.Progress.not_ready, try session.step());
            self.seen += 1;
        }
    }
};
test "chunk file idle producer and write progress both consume an explicit finite budget" {
    for ([_]bool{ false, true }) |sealed| {
        var h = try Harness.init();
        defer h.deinit();
        if (sealed) try h.sealed();
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var drain: Drain = .{};
        var idle: Idle = .{};
        const driver: output.Driver = if (sealed) drain.driver() else .{ .context = &idle, .run = Idle.run };
        var status: output.Status = .{};
        try expectError(error.ExportWorkLimit, output.publish(io, tmp.dir, "published", h.storage, h.scratch, driver, .{ .max_steps = 3, .bytes_per_step = 1 }, &status));
        try equal(@as(u64, 3), status.steps_used);
        if (!sealed) try equal(@as(usize, 3), idle.seen);
        try expect(status.accepted == null and h.storage.status().producer_closed);
        try absent(tmp.dir, "published");
        try emptyPrivateContainer(tmp.dir, status);
    }
}

const IgnoreFailure = struct {
    observed: ?anyerror = null,
    fn run(context: *anyopaque, session: *output.Session) !void {
        const self: *IgnoreFailure = @ptrCast(@alignCast(context));
        while (true) {
            _ = session.step() catch |err| {
                self.observed = err;
                // Swallowing an error or reporting the callback as successful
                // must never manufacture an ExportCompletion.
                try expectError(err, session.step());
                return;
            };
        }
    }
};
test "chunk file a swallowed progress error cannot turn the private attempt into success" {
    var h = try Harness.init();
    defer h.deinit();
    try h.sealed();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var driver: IgnoreFailure = .{};
    var status: output.Status = .{};
    try expectError(error.ExportWorkLimit, output.publish(io, tmp.dir, "published", h.storage, h.scratch, .{ .context = &driver, .run = IgnoreFailure.run }, .{ .max_steps = 1, .bytes_per_step = 1 }, &status));
    try equal(@as(?anyerror, error.ExportWorkLimit), driver.observed);
    try expect(status.accepted == null);
    try emptyPrivateContainer(tmp.dir, status);
}

test "chunk file excludes preattached manual ack owners including duplicate and late capabilities" {
    var h = try Harness.init();
    defer h.deinit();
    try h.sealed();
    var exporter = try r.Exporter.init(h.storage, h.scratch);
    const data = (try exporter.poll()).?;
    _ = try exporter.encodeLease(data);
    try exporter.ack(data); // Ownership only, no sink receipt.
    try expectError(error.StaleLease, exporter.ack(data));
    const terminal = (try exporter.poll()).?;
    _ = try exporter.encodeLease(terminal);
    try exporter.ack(terminal);
    try expectError(error.UnconfirmedWrites, exporter.completion());
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var drain: Drain = .{};
    var status: output.Status = .{};
    try expectError(error.InUse, output.publish(io, tmp.dir, "published", h.storage, h.scratch, drain.driver(), limits, &status));
    try equal(@as(usize, 0), drain.calls);
    try expect(status.accepted == null);
    try expectError(error.StaleLease, exporter.ack(terminal));
    try expectError(error.StaleLease, exporter.ack(data));
    try exporter.deinit();
    try emptyPrivateContainer(tmp.dir, status);
}

const LongCapture = struct {
    storage: *r.Storage,
    fn drainData(session: *output.Session) !void {
        while (true) switch (try session.step()) {
            .not_ready => return,
            .would_block, .progress, .frame_accepted => {},
            .complete => return error.UnexpectedTerminal,
        };
    }
    fn run(context: *anyopaque, session: *output.Session) !void {
        const self: *LongCapture = @ptrCast(@alignCast(context));
        try equal(output.Progress.not_ready, try session.step());
        try equal(r.CaptureResult.retained, self.storage.appendInput(step(0, .begin), frontier(0)));
        for (1..5001) |index| {
            const n: u64 = @intCast(index);
            try equal(r.CaptureResult.retained, self.storage.appendInput(input(n), frontier(n)));
            try equal(r.CaptureResult.retained, self.storage.appendSchedule(schedule(n), frontier(n)));
            if (index % 100 == 0) {
                try equal(r.CaptureResult.retained, self.storage.flush());
                try drainData(session);
            }
        }
        try equal(r.CaptureResult.retained, self.storage.finish(step(5001, .end)));
        var drain: Drain = .{};
        try Drain.run(&drain, session);
    }
};
test "chunk file over 4096 inputs and schedules streams through unchanged fixed recording RAM" {
    var h = try Harness.init();
    defer h.deinit();
    const before = r.ramUsage();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var driver: LongCapture = .{ .storage = h.storage };
    var status: output.Status = .{};
    const result = try output.publish(io, tmp.dir, "published", h.storage, h.scratch, .{ .context = &driver, .run = LongCapture.run }, limits, &status);
    const frame = try framing(tmp.dir, "published/" ++ output.file_name);
    try equal(@as(u64, 5002), frame.total_inputs);
    try equal(@as(u64, 5000), frame.total_schedule);
    try equal(frame.total_bytes, result.completion.total_bytes);
    try std.testing.expectEqualDeep(before, r.ramUsage());
}


test "chunk file invalid budgets do not reserve output or consume exporter ownership" {
    for ([_]output.Limits{ .{ .max_steps = 0, .bytes_per_step = 1 }, .{ .max_steps = 1, .bytes_per_step = 0 } }) |invalid| {
        var h = try Harness.init();
        defer h.deinit();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var drain: Drain = .{};
        var status: output.Status = .{};
        try expectError(error.InvalidLimits, output.publish(io, tmp.dir, "published", h.storage, h.scratch, drain.driver(), invalid, &status));
        try expect(!h.storage.exporter_ever_attached and !status.publication.container_retained);
        try equal(@as(usize, 0), drain.calls);
        try absent(tmp.dir, "published");
    }
}

const RejectAfterComplete = struct {
    fn run(context: *anyopaque, session: *output.Session) !void {
        try Drain.run(context, session);
        return error.HostRejectedExport;
    }
};
test "chunk file callback failure after a confirmed terminal still cannot publish" {
    var h = try Harness.init();
    defer h.deinit();
    try h.sealed();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var drain: Drain = .{};
    var status: output.Status = .{};
    try expectError(error.HostRejectedExport, output.publish(io, tmp.dir, "published", h.storage, h.scratch, .{ .context = &drain, .run = RejectAfterComplete.run }, limits, &status));
    try expect(status.accepted == null and h.storage.status().incomplete);
    try absent(tmp.dir, "published");
    try emptyPrivateContainer(tmp.dir, status);
}


const CheckEachStep = struct {
    status: *output.Status,
    byte_budget: usize,
    complete_checks: usize = 0,

    fn run(context: *anyopaque, session: *output.Session) !void {
        const self: *CheckEachStep = @ptrCast(@alignCast(context));
        const root = spy.root.?;
        while (true) {
            const before_size = (try root.statFile(io, output.file_name, .{})).size;
            const before_calls = spy.calls;
            const before_steps = self.status.steps_used;
            const before_confirmed = self.status.confirmed_file_bytes;
            const progress = try session.step();
            const after_size = (try root.statFile(io, output.file_name, .{})).size;
            try expect(after_size >= before_size);
            try expect(after_size - before_size <= self.byte_budget);
            try expect(spy.calls - before_calls <= 1);
            try equal(before_steps + 1, self.status.steps_used);
            try equal(after_size - before_size, self.status.confirmed_file_bytes - before_confirmed);
            if (progress == .complete) {
                const completed_calls = spy.calls;
                const completed_steps = self.status.steps_used;
                const completed_confirmed = self.status.confirmed_file_bytes;
                for (0..3) |_| {
                    try equal(output.Progress.complete, try session.step());
                    try equal(completed_calls, spy.calls);
                    try equal(completed_steps, self.status.steps_used);
                    try equal(completed_confirmed, self.status.confirmed_file_bytes);
                    try equal(after_size, (try root.statFile(io, output.file_name, .{})).size);
                    self.complete_checks += 1;
                }
                return;
            }
            try expect(progress != .not_ready); // Fixture producer is already sealed.
        }
    }
};
test "chunk file each actual step obeys byte budget and repeated complete does no work" {
    for ([_]Mode{ .none, .short_writes, .zero_then_short }) |mode| {
        for ([_]usize{ 1, 13, 333 }) |byte_budget| {
            var h = try Harness.init();
            defer h.deinit();
            try h.sealed();
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            spy = .{ .mode = mode };
            var vtable = testVtable();
            const wrapped: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
            var status: output.Status = .{};
            var driver: CheckEachStep = .{ .status = &status, .byte_budget = byte_budget };
            const result = try output.publish(wrapped, tmp.dir, "published", h.storage, h.scratch, .{ .context = &driver, .run = CheckEachStep.run }, .{ .max_steps = 100_000, .bytes_per_step = byte_budget }, &status);
            const frame = try framing(tmp.dir, "published/" ++ output.file_name);
            try equal(frame.total_bytes, result.completion.total_bytes);
            try expect(spy.max_offered_bytes > 0 and spy.max_offered_bytes <= byte_budget);
            try equal(@as(usize, 3), driver.complete_checks);
        }
    }
}

const SwallowAfterAcknowledgement = struct {
    storage: *r.Storage,
    status: *output.Status,
    failures_observed: usize = 0,

    fn run(context: *anyopaque, session: *output.Session) !void {
        const self: *SwallowAfterAcknowledgement = @ptrCast(@alignCast(context));
        var drain: Drain = .{};
        try Drain.run(&drain, session);
        try expect(self.storage.status().terminal_acknowledged);
        try expect(!self.storage.status().incomplete);
        _ = try framing(spy.root.?, output.file_name);
        const completed_calls = spy.calls;
        const completed_steps = self.status.steps_used;
        const completed_bytes = self.status.confirmed_file_bytes;
        // Failure comes AFTER the genuine terminal ack. Deliberately swallow
        // every subsequent step failure and return callback success anyway.
        self.storage.fail(.cancelled_by_host, frontier(1));
        for (0..3) |_| {
            try expectError(error.ExportFailed, session.step());
            self.failures_observed += 1;
            try equal(completed_calls, spy.calls);
            try equal(completed_steps, self.status.steps_used);
            try equal(completed_bytes, self.status.confirmed_file_bytes);
            try equal(completed_bytes, (try spy.root.?.statFile(io, output.file_name, .{})).size);
        }
    }
};
test "chunk file swallowed failure after terminal acknowledgement stays sticky and private" {
    var h = try Harness.init();
    defer h.deinit();
    try h.sealed();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    spy = .{};
    var vtable = testVtable();
    const wrapped: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
    var status: output.Status = .{};
    var driver: SwallowAfterAcknowledgement = .{ .storage = h.storage, .status = &status };
    try expectError(error.ExportFailed, output.publish(wrapped, tmp.dir, "published", h.storage, h.scratch, .{ .context = &driver, .run = SwallowAfterAcknowledgement.run }, limits, &status));
    try equal(@as(usize, 3), driver.failures_observed);
    try expect(h.storage.status().terminal_acknowledged and h.storage.status().incomplete);
    try equal(c.TerminalReason.cancelled_by_host, h.storage.status().reason);
    try expect(status.accepted == null and !status.file_sync_completed);
    try absent(tmp.dir, "published");
    try emptyPrivateContainer(tmp.dir, status);
}

// These small synthetic observations exercise publisher plumbing and fault
// boundaries only. They are not runtime or original-audio provenance evidence;
// the separate public replay integration uses actual original Opus Render output.
const FixtureObservation = struct {
    requested_frames: u32 = 4,
    frame_before: u64 = 0,
    frame_after: u64 = 4,
    call_sequence_before: u64 = 0,
    call_sequence_after: u64 = 2,
    completed: bool = true,
};
const fixture_samples = [_]f32{ 0.0, -0.0, 0.125, -0.25, 0.5, -0.5, 1.0, -1.0 };
fn pcmMarker(order: u64, frames: u64, calls: u64, kind: s.RuntimeStepKind, count: u32) s.Input {
    return .{ .position = .{ .control_tick = 0, .accepted_control_frame = frames, .input_order = order }, .payload = .{ .runtime_step = .{
        .profile = .stream_serial_v1, .kind = kind, .context = 1, .frame_count = count,
        .render_call_sequence = calls, .render_gate = 0, .next_command_sequence = 1, .next_request_id = 1,
    } } };
}
const PcmFixture = struct {
    h: Harness,
    capture: pcm.Capture,
    fn init() !PcmFixture {
        var h = try Harness.init();
        errdefer h.deinit();
        try equal(r.CaptureResult.retained, h.storage.appendInput(pcmMarker(0, 0, 0, .begin, 0), frontier(0)));
        return .{ .h = h, .capture = try pcm.Capture.init(h.storage) };
    }
    fn deinit(self: *PcmFixture) void {
        self.h.deinit();
    }
    fn seal(self: *PcmFixture, append_pcm: bool) !void {
        try equal(r.CaptureResult.retained, self.h.storage.appendInput(pcmMarker(1, 0, 0, .render, 4), frontier(0)));
        if (append_pcm) try self.capture.appendSuccessfulRender(FixtureObservation{}, &fixture_samples);
        try equal(r.CaptureResult.retained, self.h.storage.finish(pcmMarker(2, 4, 2, .end, 0)));
    }
};

const ProofVisibility = struct {
    capture: *pcm.Capture,
    status: *output.Status,
    parent: std.Io.Dir,
    returned: ?output.PublishedWithOriginalPcm = null,
    saw_driver_complete: bool = false,
    saw_sync: bool = false,
    saw_commit: bool = false,

    fn beforeSync(self: *ProofVisibility) !void {
        try expect(self.returned == null and self.capture.phase == .active);
        try expect(self.status.accepted != null and !self.status.file_sync_completed);
        try expect(!self.status.publication.payload_published);
        try absent(self.parent, "published");
        self.saw_sync = true;
    }
    fn beforeCommit(self: *ProofVisibility) !void {
        // Candidate is already validated, yet neither result nor Status exposes
        // a proof until the no-replace rename succeeds and publish returns.
        try expect(self.returned == null and self.capture.phase == .finished);
        try expect(self.status.accepted != null and self.status.file_sync_completed);
        try expect(!self.status.publication.payload_published);
        try absent(self.parent, "published");
        self.saw_commit = true;
    }
};
const PcmDriver = struct {
    fixture: *PcmFixture,
    probe: ?*ProofVisibility = null,
    fn run(context: *anyopaque, session: *output.Session) !void {
        const self: *PcmDriver = @ptrCast(@alignCast(context));
        try self.fixture.seal(true);
        var drain: Drain = .{};
        try Drain.run(&drain, session);
        if (self.probe) |probe| {
            try expect(probe.returned == null and probe.capture.phase == .active);
            try expect(probe.status.accepted == null and !probe.status.file_sync_completed);
            try expect(!probe.status.publication.payload_published);
            try absent(probe.parent, "published");
            probe.saw_driver_complete = true;
        }
    }
    fn driver(self: *PcmDriver) output.Driver {
        return .{ .context = self, .run = run };
    }
};
fn failedPcmAttempt(fixture: *PcmFixture, dir: std.Io.Dir) !void {
    try expect(fixture.capture.phase == .failed);
    try expectError(error.InvalidState, fixture.capture.appendSuccessfulRender(FixtureObservation{}, &fixture_samples));
    var drain: Drain = .{};
    var retry_status: output.Status = .{};
    try expectError(error.InvalidState, output.publishWithOriginalPcm(io, dir, "retry", fixture.h.storage, fixture.h.scratch, &fixture.capture, drain.driver(), limits, &retry_status));
    try expect(fixture.capture.phase == .failed and !retry_status.publication.container_retained);
    try equal(@as(usize, 0), drain.calls);
    try absent(dir, "retry");
}

test "chunk PCM publication exposes validated original proof only after no-replace success" {
    var fixture = try PcmFixture.init();
    defer fixture.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var status: output.Status = .{};
    var probe: ProofVisibility = .{ .capture = &fixture.capture, .status = &status, .parent = tmp.dir };
    var driver: PcmDriver = .{ .fixture = &fixture, .probe = &probe };
    spy = .{ .proof_probe = &probe };
    var vtable = testVtable();
    const wrapped: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
    probe.returned = try output.publishWithOriginalPcm(wrapped, tmp.dir, "published", fixture.h.storage, fixture.h.scratch, &fixture.capture, driver.driver(), limits, &status);
    const result = probe.returned.?;
    try expect(probe.saw_driver_complete and probe.saw_sync and probe.saw_commit);
    try expect(status.publication.payload_published and result.published.file_sync_completed);
    try result.original_pcm.validate();
    const frame = try framing(tmp.dir, "published/" ++ output.file_name);
    try equal(frame.total_bytes, result.published.completion.total_bytes);
    try equal(frame.total_bytes, result.original_pcm.source_bytes);
    try equal(frame.total_frames, result.original_pcm.source_container_frames);
    try equal(@as(u64, 4), result.original_pcm.audio_frames);
    try equal(@as(u64, 1), result.original_pcm.render_calls);
    try std.testing.expectEqualDeep(frame.terminal_hash, result.original_pcm.source_terminal_hash);
    var encoded: [pcm.proof_bytes]u8 = undefined;
    const decoded = try pcm.decode(try pcm.encode(&encoded, result.original_pcm));
    var verifier = try pcm.Verifier.init(decoded, pcm.SourceBinding.fromFraming(frame, 4));
    try verifier.appendSuccessfulRender(FixtureObservation{}, &fixture_samples);
    try (try verifier.finish()).requireOriginalMatch();
    try expect(fixture.capture.phase == .finished);
    try expectError(error.InvalidState, fixture.capture.appendSuccessfulRender(FixtureObservation{}, &fixture_samples));
    // Re-entering with a consumed capture cannot produce another result. It also
    // cannot remove or change the independently returned successful proof.
    var drain: Drain = .{};
    var retry_status: output.Status = .{};
    try expectError(error.InvalidState, output.publishWithOriginalPcm(io, tmp.dir, "retry", fixture.h.storage, fixture.h.scratch, &fixture.capture, drain.driver(), limits, &retry_status));
    try equal(@as(usize, 0), drain.calls);
    try expect(!retry_status.publication.container_retained);
    try decoded.validate();
    try failedPcmAttempt(&fixture, tmp.dir);
}

test "chunk PCM publication preflight refusal consumes capture but preserves existing files and exporter" {
    var fixture = try PcmFixture.init();
    defer fixture.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "published", .{ .exclusive = true });
    try file.writeStreamingAll(io, "original destination");
    file.close(io);
    var drain: Drain = .{};
    var status: output.Status = .{};
    try expectError(error.PathAlreadyExists, output.publishWithOriginalPcm(io, tmp.dir, "published", fixture.h.storage, fixture.h.scratch, &fixture.capture, drain.driver(), limits, &status));
    try expect(status.accepted == null and !status.publication.container_retained);
    try expect(!fixture.h.storage.exporter_ever_attached);
    try equal(@as(usize, 0), drain.calls);
    const bytes = try tmp.dir.readFileAlloc(io, "published", a, .limited(128));
    defer a.free(bytes);
    try std.testing.expectEqualStrings("original destination", bytes);
    try failedPcmAttempt(&fixture, tmp.dir);
}

test "chunk PCM publication invalid limits permanently fail capture before reservation" {
    for ([_]output.Limits{ .{ .max_steps = 0, .bytes_per_step = 1 }, .{ .max_steps = 1, .bytes_per_step = 0 } }) |invalid| {
        var fixture = try PcmFixture.init();
        defer fixture.deinit();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var drain: Drain = .{};
        var status: output.Status = .{};
        try expectError(error.InvalidLimits, output.publishWithOriginalPcm(io, tmp.dir, "published", fixture.h.storage, fixture.h.scratch, &fixture.capture, drain.driver(), invalid, &status));
        try expect(status.accepted == null and !status.publication.container_retained);
        try expect(!fixture.h.storage.exporter_ever_attached);
        try equal(@as(usize, 0), drain.calls);
        try failedPcmAttempt(&fixture, tmp.dir);
    }
}

test "chunk PCM publication failed capture and foreign storage cannot start a publication" {
    for ([_]bool{ false, true }) |foreign| {
        var fixture = try PcmFixture.init();
        defer fixture.deinit();
        var other = try Harness.init();
        defer other.deinit();
        if (!foreign) fixture.capture.fail();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var drain: Drain = .{};
        var status: output.Status = .{};
        const storage = if (foreign) other.storage else fixture.h.storage;
        const scratch = if (foreign) other.scratch else fixture.h.scratch;
        const expected = if (foreign) error.ProofBindingMismatch else error.InvalidState;
        try expectError(expected, output.publishWithOriginalPcm(io, tmp.dir, "published", storage, scratch, &fixture.capture, drain.driver(), limits, &status));
        try expect(status.accepted == null and !status.publication.container_retained);
        try expect(!fixture.h.storage.exporter_ever_attached and !other.storage.exporter_ever_attached);
        try equal(@as(usize, 0), drain.calls);
        try failedPcmAttempt(&fixture, tmp.dir);
    }
}

test "chunk PCM publication uncertain data and terminal writes never expose a proof" {
    for ([_]Mode{ .before_data, .partial_data, .all_data, .partial_final, .all_final }) |mode| {
        var fixture = try PcmFixture.init();
        defer fixture.deinit();
        try fixture.seal(true);
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        spy = .{ .mode = mode };
        var vtable = testVtable();
        const wrapped: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
        var drain: Drain = .{};
        var status: output.Status = .{};
        var result: ?output.PublishedWithOriginalPcm = null;
        const attempt = output.publishWithOriginalPcm(wrapped, tmp.dir, "published", fixture.h.storage, fixture.h.scratch, &fixture.capture, drain.driver(), limits, &status);
        if (attempt) |success| {
            result = success;
        } else |err| try expect(err == error.InputOutput);
        try expect(result == null and spy.failed);
        try equal(mode == .all_final, spy.complete_raw_file_observed);
        try expect(status.accepted == null and !status.file_sync_completed);
        try expect(!fixture.h.storage.status().terminal_acknowledged);
        try absent(tmp.dir, "published");
        try emptyPrivateContainer(tmp.dir, status);
        try failedPcmAttempt(&fixture, tmp.dir);
    }
}

test "chunk PCM publication sync failure and cancellation after accepted bytes invalidate capture" {
    for ([_]Mode{ .sync_error, .late_cancel }) |mode| {
        var fixture = try PcmFixture.init();
        defer fixture.deinit();
        try fixture.seal(true);
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        spy = .{ .mode = mode, .storage = fixture.h.storage };
        var vtable = testVtable();
        const wrapped: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
        var drain: Drain = .{};
        var status: output.Status = .{};
        const expected = if (mode == .sync_error) error.InputOutput else error.ExportFailed;
        try expectError(expected, output.publishWithOriginalPcm(wrapped, tmp.dir, "published", fixture.h.storage, fixture.h.scratch, &fixture.capture, drain.driver(), limits, &status));
        try expect(status.accepted != null and !status.publication.payload_published);
        try equal(mode == .late_cancel, status.file_sync_completed);
        try expect(fixture.h.storage.status().incomplete);
        try absent(tmp.dir, "published");
        try emptyPrivateContainer(tmp.dir, status);
        try failedPcmAttempt(&fixture, tmp.dir);
    }
}

test "chunk PCM publication commit failure discards privately finished proof and preserves winner" {
    var fixture = try PcmFixture.init();
    defer fixture.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var status: output.Status = .{};
    var probe: ProofVisibility = .{ .capture = &fixture.capture, .status = &status, .parent = tmp.dir };
    var driver: PcmDriver = .{ .fixture = &fixture, .probe = &probe };
    spy = .{ .mode = .publish_race, .proof_probe = &probe };
    var vtable = testVtable();
    const wrapped: std.Io = .{ .userdata = io.userdata, .vtable = &vtable };
    const attempt = output.publishWithOriginalPcm(wrapped, tmp.dir, "published", fixture.h.storage, fixture.h.scratch, &fixture.capture, driver.driver(), limits, &status);
    if (attempt) |success| {
        probe.returned = success;
    } else |err| try expect(err == error.PathAlreadyExists);
    try expect(probe.returned == null and probe.saw_driver_complete and probe.saw_sync and probe.saw_commit);
    try expect(status.accepted != null and status.file_sync_completed and !status.publication.payload_published);
    try expect(!fixture.h.storage.exporter_attached.load(.acquire));
    try equal(.removed, status.publication.payload_cleanup);
    try absent(tmp.dir, "published/" ++ output.file_name);
    const bytes = try tmp.dir.readFileAlloc(io, "published/foreign", a, .limited(128));
    defer a.free(bytes);
    try std.testing.expectEqualStrings("preserve foreign destination", bytes);
    try failedPcmAttempt(&fixture, tmp.dir);
}

test "chunk PCM publication missing terminal acknowledgement cannot finish capture" {
    for ([_]usize{ 0, 1, 4 }) |steps| {
        var fixture = try PcmFixture.init();
        defer fixture.deinit();
        try fixture.seal(true);
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var driver: EarlyReturn = .{ .steps = steps };
        var status: output.Status = .{};
        try expectError(error.ExportNotFinished, output.publishWithOriginalPcm(io, tmp.dir, "published", fixture.h.storage, fixture.h.scratch, &fixture.capture, .{ .context = &driver, .run = EarlyReturn.run }, limits, &status));
        try expect(status.accepted == null and !fixture.h.storage.status().terminal_acknowledged);
        try absent(tmp.dir, "published");
        try emptyPrivateContainer(tmp.dir, status);
        try failedPcmAttempt(&fixture, tmp.dir);
    }
}

test "chunk PCM publication unfinished producer cannot turn idle progress into proof" {
    var fixture = try PcmFixture.init();
    defer fixture.deinit();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var driver: EarlyReturn = .{ .steps = 1 };
    var status: output.Status = .{};
    try expectError(error.ExportNotFinished, output.publishWithOriginalPcm(io, tmp.dir, "published", fixture.h.storage, fixture.h.scratch, &fixture.capture, .{ .context = &driver, .run = EarlyReturn.run }, limits, &status));
    try expect(status.accepted == null and !fixture.h.storage.status().terminal_acknowledged);
    try absent(tmp.dir, "published");
    try emptyPrivateContainer(tmp.dir, status);
    try failedPcmAttempt(&fixture, tmp.dir);
}

test "chunk PCM publication callback swallowing exporter failure cannot expose proof" {
    var fixture = try PcmFixture.init();
    defer fixture.deinit();
    try fixture.seal(true);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var driver: IgnoreFailure = .{};
    var status: output.Status = .{};
    try expectError(error.ExportWorkLimit, output.publishWithOriginalPcm(io, tmp.dir, "published", fixture.h.storage, fixture.h.scratch, &fixture.capture, .{ .context = &driver, .run = IgnoreFailure.run }, .{ .max_steps = 1, .bytes_per_step = 1 }, &status));
    try equal(@as(?anyerror, error.ExportWorkLimit), driver.observed);
    try expect(status.accepted == null);
    try absent(tmp.dir, "published");
    try emptyPrivateContainer(tmp.dir, status);
    try failedPcmAttempt(&fixture, tmp.dir);
}

test "chunk PCM publication callback rejection after terminal acknowledgement invalidates capture" {
    var fixture = try PcmFixture.init();
    defer fixture.deinit();
    try fixture.seal(true);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var drain: Drain = .{};
    var status: output.Status = .{};
    try expectError(error.HostRejectedExport, output.publishWithOriginalPcm(io, tmp.dir, "published", fixture.h.storage, fixture.h.scratch, &fixture.capture, .{ .context = &drain, .run = RejectAfterComplete.run }, limits, &status));
    try expect(status.accepted == null and fixture.h.storage.status().incomplete);
    try expect(fixture.h.storage.status().terminal_acknowledged);
    try absent(tmp.dir, "published");
    try emptyPrivateContainer(tmp.dir, status);
    try failedPcmAttempt(&fixture, tmp.dir);
}

test "chunk PCM publication missing and mismatched render frontiers reject accepted source" {
    const Corruption = enum { missing, frame, call };
    for ([_]Corruption{ .missing, .frame, .call }) |mode| {
        var fixture = try PcmFixture.init();
        defer fixture.deinit();
        try fixture.seal(mode != .missing);
        // Deliberate invalid accumulator fixtures, never real capture evidence.
        if (mode == .frame) fixture.capture.stream.audio_frames -= 1;
        if (mode == .call) fixture.capture.stream.next_call += 2;
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var drain: Drain = .{};
        var status: output.Status = .{};
        try expectError(error.IncompletePcm, output.publishWithOriginalPcm(io, tmp.dir, "published", fixture.h.storage, fixture.h.scratch, &fixture.capture, drain.driver(), limits, &status));
        try expect(status.accepted != null and status.file_sync_completed);
        try expect(!status.publication.payload_published and fixture.h.storage.status().incomplete);
        try absent(tmp.dir, "published");
        try emptyPrivateContainer(tmp.dir, status);
        try failedPcmAttempt(&fixture, tmp.dir);
    }
}

test "chunk PCM publication stale capture identity is rejected before any driver operation" {
    inline for (.{ "storage_id", "incarnation", "storage_generation", "preamble" }) |field| {
        var fixture = try PcmFixture.init();
        defer fixture.deinit();
        try fixture.seal(true);
        if (comptime std.mem.eql(u8, field, "preamble")) {
            fixture.capture.preamble.identity.seed += 1;
        } else {
            @field(fixture.capture, field) += 1;
        }
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var drain: Drain = .{};
        var status: output.Status = .{};
        try expectError(error.ProofBindingMismatch, output.publishWithOriginalPcm(io, tmp.dir, "published", fixture.h.storage, fixture.h.scratch, &fixture.capture, drain.driver(), limits, &status));
        try expect(status.accepted == null and !status.file_sync_completed);
        try expect(!status.publication.container_retained and !fixture.h.storage.exporter_ever_attached);
        try equal(@as(usize, 0), drain.calls);
        try absent(tmp.dir, "published");
        try failedPcmAttempt(&fixture, tmp.dir);
    }
}

const ChangeCaptureAfterComplete = struct {
    capture: *pcm.Capture,
    fn run(context: *anyopaque, session: *output.Session) !void {
        const self: *ChangeCaptureAfterComplete = @ptrCast(@alignCast(context));
        var drain: Drain = .{};
        try Drain.run(&drain, session);
        // Invalid host fixture: finalization must recheck binding even though
        // initial preflight passed and all file bytes were genuinely accepted.
        self.capture.incarnation += 1;
    }
};
test "chunk PCM publication finalization rechecks binding after the driver returns" {
    var fixture = try PcmFixture.init();
    defer fixture.deinit();
    try fixture.seal(true);
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var driver: ChangeCaptureAfterComplete = .{ .capture = &fixture.capture };
    var status: output.Status = .{};
    try expectError(error.ProofBindingMismatch, output.publishWithOriginalPcm(io, tmp.dir, "published", fixture.h.storage, fixture.h.scratch, &fixture.capture, .{ .context = &driver, .run = ChangeCaptureAfterComplete.run }, limits, &status));
    try expect(status.accepted != null and status.file_sync_completed);
    try absent(tmp.dir, "published");
    try emptyPrivateContainer(tmp.dir, status);
    try failedPcmAttempt(&fixture, tmp.dir);
}

//! First actual engine consumer of the finite job rules. One test thread owns
//! all producers. This is Service source-rule qualification, not concurrent
//! Host admission or an injected replay. The same decoder/rules feed Host later.
const std = @import("std");
const t = std.testing;
const N = @import("controlled_host_native_source.zig");
const J = @import("controlled_host_job_rules.zig");
const P = N.P;
const S = @import("controlled_host_job_source.zig");
const streaming = N.rt.streaming;
const order = N.native;
const opus = @import("sme-opus");
const indexer = @import("sme-stream-index");
const fixtures = @import("sme-opus-fixtures");
const trace = @import("sme-trace");

const Capture = struct {
    lanes: [3]order.Storage(2048) = @splat(.{}),
    records: [3][P.MAX_NODES]order.Record = undefined,
    lengths: [3]usize = @splat(0),
    operations: [3]u64 = @splat(0),
    worker: [512]N.Worker = undefined,
    worker_len: usize = 0,
    supply: [16]N.Supply = undefined,
    supply_len: usize = 0,
    supply_active: bool = false,
    control_ordinal: u64 = 0,
    acceptance: [16]N.Acceptance = undefined,
    acceptance_len: usize = 0,
    queries: [16]N.Query = undefined,
    query_len: usize = 0,
    throughput: [16]N.readiness.ThroughputFold = undefined,
    throughput_len: usize = 0,
    failed: bool = false,

    fn init(self: *Capture) !void {
        inline for (.{ order.Role.control, order.Role.render, order.Role.worker }, 0..) |role, i| try self.lanes[i].initInPlace(role);
    }
    fn roles(self: *Capture) order.Roles {
        return .{ .control = &self.lanes[0].collector, .render = &self.lanes[1].collector, .worker = &self.lanes[2].collector };
    }
    fn begin(self: *Capture, role: order.Role) void {
        const r = @intFromEnum(role);
        self.operations[r] += 1;
        self.lanes[r].collector.begin(self.operations[r]);
    }
    fn end(self: *Capture, role: order.Role, failed: bool) void {
        const r = @intFromEnum(role);
        self.lanes[r].collector.end(@intFromBool(failed));
        while (self.lanes[r].collector.pop()) |record| {
            if (self.lengths[r] == self.records[r].len) {
                self.failed = true;
                continue;
            }
            self.records[r][self.lengths[r]] = record;
            self.lengths[r] += 1;
        }
        if (self.lanes[r].collector.incomplete()) self.failed = true;
    }
    fn original(self: *const Capture) N.NativeInput {
        return .{ .lanes = .{ self.records[0][0..self.lengths[0]], self.records[1][0..self.lengths[1]], self.records[2][0..self.lengths[2]] } };
    }
    fn workerFact(raw: *anyopaque, value: N.stream.WorkerFact) void {
        const self: *Capture = @ptrCast(@alignCast(raw));
        if (self.worker_len == self.worker.len) {
            self.failed = true;
            return;
        }
        self.worker[self.worker_len] = .{ .operation = self.operations[2], .ordinal = self.worker_len + 1, .value = value };
        self.worker_len += 1;
    }
    fn supplyBegin(raw: *anyopaque, kind: N.readiness.SupplyKind, handle: N.readiness.Handle, frame: ?u64, parent: u64) ?*N.readiness.SupplyRead {
        const self: *Capture = @ptrCast(@alignCast(raw));
        if (self.supply_active or self.supply_len == self.supply.len) {
            self.failed = true;
            return null;
        }
        self.control_ordinal += 1;
        const entry = &self.supply[self.supply_len];
        entry.* = .{ .operation = self.operations[0], .ordinal = self.control_ordinal, .handle = handle, .requested_frame = frame, .begin_parent = parent, .read = .{ .kind = kind, .parent_attempt = parent } };
        self.supply_active = true;
        return &entry.read;
    }
    fn supplyFinish(raw: *anyopaque) u64 {
        const self: *Capture = @ptrCast(@alignCast(raw));
        if (!self.supply_active) {
            self.failed = true;
            return 0;
        }
        self.supply_active = false;
        self.supply_len += 1;
        return self.supply_len;
    }
    fn throughputFact(raw: *anyopaque, value: N.readiness.ThroughputFold) void {
        const self: *Capture = @ptrCast(@alignCast(raw));
        if (self.throughput_len == self.throughput.len) {
            self.failed = true;
            return;
        }
        self.throughput[self.throughput_len] = value;
        self.throughput_len += 1;
    }
    fn request(self: *Capture, service: *streaming.Service, handle: streaming.Handle) !?u64 {
        self.begin(.control);
        var failed = true;
        defer self.end(.control, failed);
        const result = try service.request(handle);
        failed = false;
        return result;
    }
    fn work(self: *Capture, service: *streaming.Service) !?u64 {
        self.begin(.worker);
        var failed = true;
        defer self.end(.worker, failed);
        const result = try service.workerOne();
        failed = false;
        return result;
    }
    fn accept(self: *Capture, service: *streaming.Service) !?N.stream.Accepted {
        if (self.acceptance_len == self.acceptance.len) return error.CaptureCapacity;
        self.begin(.control);
        var failed = true;
        defer self.end(.control, failed);
        self.control_ordinal += 1;
        const record = &self.acceptance[self.acceptance_len];
        record.* = .{ .operation = self.operations[0], .ordinal = self.control_ordinal, .evidence = .{} };
        self.acceptance_len += 1;
        const result = try service.acceptCompletedWithBatchObserved(.{ .accepted_control_frame = 0, .control_tick = self.operations[0], .input_order = 0 }, 0, &record.evidence);
        failed = false;
        return result;
    }
    fn query(self: *Capture, service: *streaming.Service, handle: streaming.Handle) !void {
        if (self.query_len == self.queries.len) return error.CaptureCapacity;
        self.begin(.control);
        var failed = true;
        defer self.end(.control, failed);
        const position: trace.schema.Position = .{ .accepted_control_frame = 0, .control_tick = self.operations[0], .input_order = 0 };
        self.control_ordinal += 1;
        const record = &self.queries[self.query_len];
        record.* = .{ .operation = self.operations[0], .ordinal = self.control_ordinal, .key = .{ .handle = handle, .context = 19, .control_epoch = 1, .position = position }, .read = .{}, .returned = null };
        self.query_len += 1;
        record.returned = try service.readinessObserved(handle, position, 19, 1, &record.read, record.key, null);
        failed = false;
    }
};
const Memory = struct {
    bytes: []const u8 = fixtures.cases[0].encoded,
    fn read(raw: *anyopaque, offset: u64, destination: []u8) opus.Error!void {
        const self: *Memory = @ptrCast(@alignCast(raw));
        if (offset > self.bytes.len or destination.len > self.bytes.len - offset) return error.TruncatedContainer;
        @memcpy(destination, self.bytes[@intCast(offset)..][0..destination.len]);
    }
};
fn smallProfile() streaming.StreamCapacityProfile {
    // Same actual 48 job slots as this finite pass. Smaller owned audio buffers
    // are an explicit Service-test profile, not the Host release profile.
    return .{ .max_streams = 2, .ring_frames = 1024, .decode_chunk_frames = 128, .critical_frames = 64, .low_frames = 256, .high_frames = 768, .max_encoded_chunk_bytes = 65536 };
}

fn captureActual(c: *Capture) !N.ServiceIdentity {
    var memory: Memory = .{};
    var index = try indexer.build(t.allocator, memory.bytes, .{ .interval_frames = 4800, .target_chunk_bytes = 1024, .max_chunk_bytes = 65536 });
    defer index.deinit();
    const service = try streaming.Service.create(t.allocator, smallProfile());
    defer service.destroy() catch @panic("actual Service test cleanup retained custody");
    // Copied at actual birth, under this sole test owner's exclusion. This is
    // a test lineage only; the Host uses its independently captured birth fact.
    const identity: N.ServiceIdentity = .{ .service = 1, .runtime_generation = 7, .job_slots = service.profile.job_capacity, .stream_slots = service.profile.max_streams, .initial_next_job = service.next_job };
    try service.attachOrderSemanticSpanQuiescent(c.roles());
    defer service.detachOrderSemanticSpanQuiescent(c.roles()) catch @panic("actual Service exact detach failed");
    service.public_causal_worker_sink = .{ .context = c, .emit = Capture.workerFact };
    service.readiness_supply_sink = .{ .context = c, .begin = Capture.supplyBegin, .finish = Capture.supplyFinish, .throughput = Capture.throughputFact };
    defer {
        service.public_causal_worker_sink = null;
        service.readiness_supply_sink = null;
    }
    c.begin(.worker);
    var asset = service.prepareAsset(.{
        .sound_index = 0,
        .sound = .{ .key = .{ .id = 11 }, .storage = .streaming, .layout = index.info.layout, .channels = index.info.channels, .channel_mask = index.info.channel_mask, .frames = index.info.audible_frames, .blob_length = memory.bytes.len, .audio_hash = index.encoded_hash, .chunks = .{ .count = @intCast(index.chunks.len) }, .seeks = .{ .count = @intCast(index.seeks.len) } },
        .codec = index.info.codec(@splat(1)),
        .chunks = index.chunks,
        .seeks = index.seeks,
        .source = .{ .context = &memory, .length = memory.bytes.len, .read_at = Memory.read },
    }) catch |err| {
        c.end(.worker, true);
        return err;
    };
    c.end(.worker, false);
    defer {
        asset.retire();
        std.debug.assert(asset.canDestroy());
    }
    c.begin(.control);
    const handle = service.open(&asset, .{ .generation = identity.runtime_generation, .transport_epoch = 3, .group = 21, .layer = 31 }) catch |err| {
        c.end(.control, true);
        return err;
    };
    c.end(.control, false);
    // Every callback above remains installed through genuine final close. On
    // an earlier test error, bounded real drain/close preserves actual custody.
    defer {
        for (0..4) |_| {
            _ = c.work(service) catch @panic("actual Service Worker cleanup failed");
            _ = c.accept(service) catch @panic("actual Service acceptance cleanup failed");
        }
        c.begin(.control);
        service.close(handle) catch @panic("actual Service close failed");
        c.end(.control, false);
    }
    for (0..2) |_| {
        const job = (try c.request(service, handle)) orelse return error.ExpectedActualJob;
        try c.query(service, handle); // queued acquire
        try t.expectEqual(job, (try c.work(service)).?);
        try t.expect((try c.work(service)) == null); // actual completed negative
        try c.query(service, handle); // completed acquire
        try t.expectEqual(job, (try c.accept(service)).?.input.payload.worker.job);
        try t.expect((try c.accept(service)) == null); // actual free negatives
        try c.query(service, handle); // free acquire
    }
    return identity;
}

test "actual Service job reuse and decisive negative scans feed the finite builder" {
    if (!order.supported_target) return error.SkipZigTest;
    const captured = try t.allocator.create(Capture);
    defer t.allocator.destroy(captured);
    captured.* = .{};
    try captured.init();
    const identity = try captureActual(captured);
    try t.expect(!captured.failed and !captured.supply_active);
    const source: S.Original = .{ .native = captured.original(), .service = identity, .worker = captured.worker[0..captured.worker_len], .supply = captured.supply[0..captured.supply_len], .acceptance = captured.acceptance[0..captured.acceptance_len], .queries = captured.queries[0..captured.query_len] };
    const storage = try t.allocator.create(S.Storage);
    defer t.allocator.destroy(storage);
    const scratch = try t.allocator.create(S.Storage);
    defer t.allocator.destroy(scratch);
    const result = try S.compile(source, storage);
    const admitted = try S.admit(source, &result, scratch);
    const decoded = result.native;
    const jobs = result.jobs;
    try t.expect(jobs.edges.len > 0 and jobs.initial_free_required.len > 0 and jobs.closed_tail_required.len > 0);
    try t.expectEqual(@as(usize, 2), jobs.selection_policy_required.len);
    try t.expectEqual(@as(usize, 2), captured.supply_len);
    try t.expect(captured.supply[0].read.job_slot == captured.supply[1].read.job_slot);
    try t.expectEqual(decoded.points.len, (try P.preflight(&admitted.plan)).node_count);
    // Disposable bounded copies leave the actual original corpus immutable.
    // A field unused by job-state derivation is still bound as source evidence.
    const acceptance_copy = try t.allocator.dupe(N.Acceptance, source.acceptance);
    defer t.allocator.free(acceptance_copy);
    var mutant = source;
    mutant.acceptance = acceptance_copy;
    acceptance_copy[0].evidence.selected.?.content_hash[0] ^= 1;
    try t.expectError(error.Corrupt, S.admit(mutant, &result, scratch));
    @memcpy(acceptance_copy, source.acceptance);
    acceptance_copy[0].evidence.completed[48].job = 1;
    try t.expectError(error.Corrupt, S.compile(mutant, scratch));
    const query_copy = try t.allocator.dupe(N.Query, source.queries);
    defer t.allocator.free(query_copy);
    mutant = source;
    mutant.queries = query_copy;
    query_copy[0].read.states[12] = 1;
    try t.expectError(error.Corrupt, S.compile(mutant, scratch));
    var changed = result;
    changed.original_length += 1;
    try t.expectError(error.Corrupt, S.admit(source, &changed, scratch));
    changed = result;
    changed.plan.version += 1;
    try t.expectError(error.Corrupt, S.admit(source, &changed, scratch));
    var missing = source;
    missing.worker = source.worker[0 .. source.worker.len - 1];
    try t.expectError(error.Corrupt, S.compile(missing, scratch));
    const worker_copy = try t.allocator.dupe(N.Worker, source.worker);
    defer t.allocator.free(worker_copy);
    mutant = source;
    mutant.worker = worker_copy;
    var mutated_clock = false;
    for (worker_copy) |*fact| {
        if (fact.value == .clock) {
            // A deliberately corrupted copy, never an engine input/sample.
            fact.value.clock.available = true;
            fact.value.clock.value ^= 1;
            try t.expectError(error.Corrupt, S.admit(mutant, &result, scratch));
            mutated_clock = true;
            break;
        }
    }
    try t.expect(mutated_clock);
    _ = try S.admit(source, &result, scratch);
    var uncovered: usize = 0;
    for (jobs.covered_pairs) |covered| if (!covered) {
        uncovered += 1;
    };
    try t.expect(uncovered > 0); // no accidental all-family coverage claim
    std.debug.print("actual-job-rules: nodes={d} pairs={d} edges={d} tail_obligations={d} selection_obligations={d} uncovered_pairs={d} work={d} original_bytes={d} storage={d}\n", .{ decoded.points.len, decoded.pairs.len, jobs.edges.len, jobs.closed_tail_required.len, jobs.selection_policy_required.len, uncovered, jobs.work, result.original_length, @sizeOf(S.Storage) });
}

fn nativeOperation() [6]order.Record {
    return .{
        .{ .role = .control, .sequence = 1, .operation = 1, .point_ordinal = 1, .kind = .begin, .edge = .before },
        .{ .role = .control, .sequence = 2, .operation = 1, .point_ordinal = 2, .kind = .point, .site = .runtime_control_horizon, .edge = .before },
        .{ .role = .control, .sequence = 3, .operation = 1, .point_ordinal = 3, .kind = .point, .site = .runtime_control_accept_frame, .edge = .before },
        .{ .role = .control, .sequence = 4, .operation = 1, .point_ordinal = 4, .kind = .point, .site = .runtime_control_accept_frame, .edge = .after, .value = 0 },
        .{ .role = .control, .sequence = 5, .operation = 1, .point_ordinal = 5, .kind = .point, .site = .runtime_control_horizon, .edge = .after, .value = 7 },
        .{ .role = .control, .sequence = 6, .operation = 1, .point_ordinal = 6, .kind = .end, .edge = .after, .point_count = 6, .result_code = 19 },
    };
}
fn nativeInput(values: []const order.Record) N.NativeInput {
    return .{ .lanes = .{ values, &.{}, &.{} } };
}
test "native decoder retains actual nested endpoint and result fields" {
    const storage = try t.allocator.create(N.DecodeStorage);
    defer t.allocator.destroy(storage);
    var records = nativeOperation();
    const decoded = try N.decodeNative(nativeInput(&records), storage, .{});
    try t.expectEqual(@as(usize, 2), decoded.pairs.len);
    try t.expectEqual(@as(u64, 2), decoded.pairs[0].before.seq);
    try t.expectEqual(@as(u64, 5), decoded.pairs[0].after.seq);
    try t.expectEqual(@as(?u64, null), decoded.pairs[1].before_value);
    try t.expectEqual(@as(?u64, 0), decoded.pairs[1].after_value);
    const first_hash = decoded.native_digest;
    records[5].result_code += 1;
    const changed = try N.decodeNative(nativeInput(&records), storage, .{});
    try t.expect(!std.mem.eql(u8, &first_hash, &changed.native_digest));
}
test "native decoder rejects missing seals wrong roles ordinals and crossed pairs" {
    const storage = try t.allocator.create(N.DecodeStorage);
    defer t.allocator.destroy(storage);
    var records = nativeOperation();
    try t.expectError(error.Corrupt, N.decodeNative(nativeInput(records[0..5]), storage, .{}));
    records[5].point_count = 5;
    try t.expectError(error.Corrupt, N.decodeNative(nativeInput(&records), storage, .{}));
    records = nativeOperation();
    records[3].role = .render;
    try t.expectError(error.Corrupt, N.decodeNative(nativeInput(&records), storage, .{}));
    records = nativeOperation();
    records[3].point_ordinal = 3;
    try t.expectError(error.Corrupt, N.decodeNative(nativeInput(&records), storage, .{}));
    records = nativeOperation();
    records[3].site = .runtime_control_horizon;
    try t.expectError(error.Corrupt, N.decodeNative(nativeInput(&records), storage, .{}));
    records = nativeOperation();
    records[2].result_code = 1;
    try t.expectError(error.Corrupt, N.decodeNative(nativeInput(&records), storage, .{}));
    records = nativeOperation();
    records[0].value = 0;
    try t.expectError(error.Corrupt, N.decodeNative(nativeInput(&records), storage, .{}));
}
test "native decoder independently enforces total pair and nesting bounds" {
    const storage = try t.allocator.create(N.DecodeStorage);
    defer t.allocator.destroy(storage);
    const records = nativeOperation();
    try t.expectError(error.Exhausted, N.decodeNative(nativeInput(&records), storage, .{ .records = 5 }));
    try t.expectError(error.Exhausted, N.decodeNative(nativeInput(&records), storage, .{ .pairs = 1 }));
    try t.expectError(error.Exhausted, N.decodeNative(nativeInput(&records), storage, .{ .nesting = 1 }));
    _ = try N.decodeNative(nativeInput(&records), storage, .{ .records = 6, .pairs = 2, .nesting = 2 });
}
test "native decoder rejects scratch alias before changing original bytes" {
    const storage = try t.allocator.create(N.DecodeStorage);
    defer t.allocator.destroy(storage);
    const records: *[6]order.Record = @ptrCast(@alignCast(storage));
    records.* = nativeOperation();
    var before: [@sizeOf(@TypeOf(records.*))]u8 = undefined;
    @memcpy(&before, std.mem.asBytes(records));
    try t.expectError(error.Corrupt, N.decodeNative(nativeInput(records), storage, .{}));
    try t.expectEqualSlices(u8, &before, std.mem.asBytes(records));
}
test "native original admission rejects cross-component and Result header aliases" {
    const storage = try t.allocator.create(S.Storage);
    defer t.allocator.destroy(storage);
    const scratch = try t.allocator.create(S.Storage);
    defer t.allocator.destroy(scratch);
    const records = nativeOperation();
    const original: S.Original = .{ .native = nativeInput(&records), .service = .{ .service = 1, .runtime_generation = 1, .job_slots = 48, .stream_slots = 2, .initial_next_job = 1 }, .worker = &.{}, .supply = &.{}, .acceptance = &.{}, .queries = &.{} };
    const result = try S.compile(original, storage);
    _ = try S.admit(original, &result, scratch);
    const bad_header: *S.Result = @ptrCast(@alignCast(scratch));
    bad_header.* = result;
    const before = bad_header.*;
    try t.expectError(error.Corrupt, S.admit(original, bad_header, scratch));
    try t.expectEqualDeep(before, bad_header.*);
    // Even a native input placed in a DIFFERENT output component is rejected
    // before the decoder overwrites it through later job or plan writes.
    const bad_records: *[6]order.Record = @ptrCast(@alignCast(&scratch.plan));
    bad_records.* = records;
    var aliased = original;
    aliased.native = nativeInput(bad_records);
    try t.expectError(error.Corrupt, S.compile(aliased, scratch));
    try t.expectEqualDeep(records, bad_records.*);
}

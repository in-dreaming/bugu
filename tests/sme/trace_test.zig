const std = @import("std");
const trace = @import("sme-trace");
const s = trace.schema;
const a = std.testing.allocator;
fn header() trace.Header {
    return .{ .compiler_version = 1, .algorithm_version = 1, .bank_content_hash = @splat(0x11), .profile = 1, .seed = 0x1020304050607080, .initial_state_hash = @splat(0x22), .sample_rate = 48000, .quantum_frames = 256, .bank_major = 1, .bank_minor = 0, .bank_build_id = 1, .generation = 1, .capacity_profile_hash = @splat(0x33) };
}
fn record() trace.ScheduleRecord {
    return .{ .kind = .executed, .command_id = 1, .context = 1, .plan_id = 1, .phase_id = 1, .plan_epoch = 1, .transport_epoch = 1, .asset_generation = 1, .planned_frame = 512, .executed_frame = 512 };
}
test "trace canonical scalar golden rejects padding endian and unknown codes" {
    var bytes: [32]u8 = undefined;
    var encoder: trace.codec.Encoder = .{ .bytes = &bytes };
    try encoder.put(@as(u16, 0x1234));
    try encoder.put(@as(i32, -2));
    try encoder.put(s.ScheduleKind.executed);
    try encoder.put(true);
    try std.testing.expectEqualSlices(u8, &.{ 0x34, 0x12, 0xfe, 0xff, 0xff, 0xff, 9, 0, 1 }, bytes[0..encoder.offset]);
    var bad_enum: trace.codec.Decoder = .{ .bytes = &.{ 0xff, 0xff } };
    try std.testing.expectError(error.InvalidEnum, bad_enum.get(s.ScheduleKind));
    var bad_bool: trace.codec.Decoder = .{ .bytes = &.{2} };
    try std.testing.expectError(error.InvalidBoolean, bad_bool.get(bool));
}
test "trace canonical envelope binary JSON CSV and default privacy" {
    var bytes: [2048]u8 = undefined;
    const records = [_]trace.ScheduleRecord{record()};
    const encoded = try trace.encode(trace.ScheduleRecord, &bytes, header(), &records);
    try std.testing.expectEqualSlices(u8, "SMESCH02", encoded[0..8]);
    try std.testing.expectEqualSlices(u8, &.{ 2, 0, 1, 0, 0, 0, 1, 0, 0, 0 }, encoded[8..18]);
    var decoded = try trace.decodeScheduleEnvelope(a, trace.scheduleEnvelope(header(), encoded), 10);
    defer decoded.deinit();
    try std.testing.expectEqualDeep(records[0], decoded.records[0]);
    const secret: s.Diagnostic = .{ .path = "C:/Users/private/stems/secret.wav", .username = "private-user", .machine = "private-machine", .serial = "SN-PRIVATE", .secret = "private-token" };
    const json = try trace.exportJson(trace.ScheduleRecord, a, header(), &records, secret);
    defer a.free(json);
    const csv = try trace.exportCsv(trace.ScheduleRecord, a, header(), &records, secret);
    defer a.free(csv);
    inline for (std.meta.fields(s.Diagnostic)) |f| {
        try std.testing.expect(std.mem.indexOf(u8, json, @field(secret, f.name)) == null);
        try std.testing.expect(std.mem.indexOf(u8, csv, @field(secret, f.name)) == null);
    }
    var parsed = try trace.importJson(trace.ScheduleRecord, a, json, 10);
    defer parsed.deinit();
    var round: [2048]u8 = undefined;
    try std.testing.expectEqualSlices(u8, encoded, try trace.encode(trace.ScheduleRecord, &round, parsed.header, parsed.records));
    try std.testing.expectEqual(s.Classification.local_only, s.fieldClassification(s.Diagnostic, "path"));
    try std.testing.expectEqual(s.Classification.sensitive, s.fieldClassification(s.Diagnostic, "secret"));
    try std.testing.expectEqual(s.Classification.public, s.fieldClassification(s.Header, "seed"));
}
test "trace unknown versions header mismatch truncation limits and missing evidence fail" {
    var bytes: [2048]u8 = undefined;
    const encoded = try trace.encode(trace.ScheduleRecord, &bytes, header(), &.{record()});
    bytes[8] = 3;
    try std.testing.expectError(error.UnknownVersion, trace.decode(trace.ScheduleRecord, a, encoded, 10));
    bytes[8] = 2;
    try std.testing.expectError(error.InvalidLength, trace.decode(trace.ScheduleRecord, a, encoded, 0));
    try std.testing.expectError(error.InvalidLength, trace.decode(trace.ScheduleRecord, a, encoded[0 .. encoded.len - 1], 10));
    var envelope = trace.scheduleEnvelope(header(), encoded);
    envelope.header.seed += 1;
    try std.testing.expectError(error.InvalidHeader, trace.decodeScheduleEnvelope(a, envelope, 10));
    var h = header();
    h.complete = false;
    try std.testing.expectError(error.IncompleteTrace, trace.encode(trace.ScheduleRecord, &bytes, h, &.{}));
}
test "trace ring actual full branch disabled loss and quiescent reset" {
    var ring: trace.Ring(trace.ScheduleRecord, 2) = .{};
    try std.testing.expect(ring.push(record()));
    try std.testing.expect(ring.push(record()));
    try std.testing.expect(!ring.push(record()));
    try std.testing.expectEqual(@as(u64, 1), ring.lost.load(.monotonic));
    try std.testing.expectError(error.IncompleteTrace, ring.requireComplete());
    try std.testing.expect(ring.pop() != null);
    try std.testing.expect(ring.pop() != null);
    try std.testing.expect(ring.pop() == null);
    try ring.resetQuiescent(2);
    try ring.requireComplete();
    try std.testing.expectEqual(@as(u64, 0), ring.lost.load(.monotonic));
    ring.setEnabled(false);
    try std.testing.expect(!ring.push(record()));
    try std.testing.expectError(error.IncompleteTrace, ring.requireComplete());
    try std.testing.expectError(error.InvalidEvent, ring.resetQuiescent(2));
}
test "trace Q16 ties-even nonfinite range and exact typed integer" {
    try std.testing.expectEqual(@as(i32, 0), try s.scalar(0.5 / 65536.0));
    try std.testing.expectEqual(@as(i32, 2), try s.scalar(1.5 / 65536.0));
    try std.testing.expectEqual(@as(i32, -2), try s.scalar(-1.5 / 65536.0));
    try std.testing.expectError(error.InvalidScalar, s.scalar(std.math.nan(f64)));
    try std.testing.expectError(error.InvalidScalar, s.scalar(std.math.inf(f64)));
    try std.testing.expectError(error.InvalidScalar, s.scalar(32768));
    const music = @import("music");
    const req: music.MusicRequest = .{ .request_id = 1, .payload = .{ .set_context = .{ .key = @enumFromInt(1), .value = .{ .integer = std.math.maxInt(i64) } } } };
    const normalized = try s.normalizeRequest(req, .offline, 1, 0, 1);
    try std.testing.expectEqual(std.math.maxInt(i64), normalized.payload.context_integer.value);
}
test "trace JSON preflight rejects excess records whitespace escaped names and depth before allocation" {
    var no_memory: [0]u8 = .{};
    var limited = std.heap.FixedBufferAllocator.init(&no_memory);
    try std.testing.expectError(error.InvalidLength, trace.importJson(s.Input, limited.allocator(), "{\"records\":[{},{}]}", 1));
    const whitespace = try a.alloc(u8, 32769);
    defer a.free(whitespace);
    @memset(whitespace, ' ');
    try std.testing.expectError(error.InvalidLength, trace.importJson(s.Input, limited.allocator(), whitespace, 0));
    try std.testing.expectError(error.InvalidEvent, trace.importJson(s.Input, limited.allocator(), "{\"rec\\u006frds\":[]}", 1));
    try std.testing.expectError(error.InvalidLength, trace.importJson(s.Input, limited.allocator(), "[[[[[[[[[[[[[[[[[0]]]]]]]]]]]]]]]]]", 1));
    try std.testing.expectEqual(@as(usize, 0), limited.end_index);
}
test "trace projections retain phase identity acquired cancellation and partial prefix" {
    const music = @import("music");
    const token: music.PhaseToken = .{ .context = @enumFromInt(1), .plan_id = @enumFromInt(2), .phase_id = @enumFromInt(3), .plan_epoch = @enumFromInt(4), .transport_epoch = @enumFromInt(5), .asset_generation = @enumFromInt(6) };
    const executed = try s.phaseRecord(.{ .token = token, .outcome = .executed, .effective_frame = 777 }, 8, 777, 9, 2);
    try std.testing.expectEqual(@as(u64, 777), executed.executed_frame);
    try std.testing.expectEqual(@as(u64, 3), executed.phase_id);
    const partial = try s.cancellationRecord(.{ .token = token, .state_before = .partially_executed, .disposition = .{ .effective = .{ .effective_frame = 800, .remaining_only = true } } }, 10, 3, .{ .requested_frame = 790, .executed_prefix_count = 2, .cancelled_suffix_start = 2, .cancelled_suffix_count = 2 });
    try std.testing.expectEqual(s.CancelScope.remaining_only, partial.cancellation_scope);
    try std.testing.expectEqual(@as(u32, 2), partial.executed_prefix_count);
    try std.testing.expectEqual(s.ExecutionState.partially_executed, partial.state_before);
    const late = try s.cancellationRecord(.{ .token = token, .state_before = .complete, .disposition = .{ .too_late = .{ .executed_frame = 777 } } }, 11, 3, .{ .requested_frame = 800, .executed_prefix_count = 3, .cancelled_suffix_start = 0, .cancelled_suffix_count = 0 });
    try std.testing.expectEqual(s.ScheduleKind.cancel_too_late, late.kind);
    const acquired = try s.cancellationRecord(.{ .token = token, .state_before = .acquired, .disposition = .{ .effective = .{ .effective_frame = 700, .remaining_only = false } } }, 1, 0, .{ .requested_frame = 600, .executed_prefix_count = 0, .cancelled_suffix_start = 0, .cancelled_suffix_count = 4 });
    try std.testing.expectEqual(s.CancelScope.all_unexecuted, acquired.cancellation_scope);
    var superseded = partial;
    superseded.kind = .superseded_after_partial;
    try superseded.validate();
    try std.testing.expectEqual(s.ExecutionState.partially_executed, superseded.state_before);
    var absent = executed;
    absent.phase_id = 0;
    try std.testing.expectError(error.InvalidEvent, absent.validate());
    absent = executed;
    absent.command_id = 0;
    try std.testing.expectError(error.InvalidEvent, absent.validate());
}
test "trace complete canonical golden bytes independent of native padding" {
    var bytes: [2048]u8 = undefined;
    const encoded = try trace.encode(s.ScheduleRecord, &bytes, header(), &.{record()});
    try std.testing.expectEqualSlices(u8, @embedFile("trace_schedule_v2.golden"), encoded);
    var decoded = try trace.decode(s.ScheduleRecord, a, @embedFile("trace_schedule_v2.golden"), 1);
    defer decoded.deinit();
    try std.testing.expectEqualDeep(record(), decoded.records[0]);
    try std.testing.expectEqual(@as(usize, 512), s.max_record_bytes);
    try std.testing.expectEqual(@as(u32, 1_000_000), s.max_events);
    try std.testing.expectEqual(@as(usize, 1024), s.default_ring_capacity);
}
const RingConcurrent = struct {
    ring: trace.Ring(u64, 16) = .{},
    fn produce(self: *@This()) void {
        for (0..10000) |i| while (!self.ring.push(i)) std.atomic.spinLoopHint();
    }
};
test "trace SPSC release acquire publication concurrent order and wrap" {
    var ctx: RingConcurrent = .{};
    const producer = try std.Thread.spawn(.{}, RingConcurrent.produce, .{&ctx});
    defer producer.join();
    for (0..10000) |expected| {
        while (true) {
            if (ctx.ring.pop()) |value| {
                try std.testing.expectEqual(@as(u64, @intCast(expected)), value);
                break;
            }
            std.atomic.spinLoopHint();
        }
    }
    var ring: trace.Ring(u64, 2) = .{};
    ring.head.store(std.math.maxInt(u64), .monotonic);
    ring.tail.store(std.math.maxInt(u64), .monotonic);
    try std.testing.expect(ring.push(42));
    try std.testing.expect(ring.push(43));
    try std.testing.expect(!ring.push(44));
    try std.testing.expectEqual(@as(u64, 42), ring.pop().?);
    try std.testing.expectEqual(@as(u64, 43), ring.pop().?);
}
test "trace private types cannot enter public schema and malformed binary allocates nothing" {
    const Private = struct { path: []const u8 };
    comptime {
        if (s.publicType(Private)) @compileError("private type entered allowlist");
    }
    var bytes: [2048]u8 = undefined;
    const encoded = try trace.encode(s.ScheduleRecord, &bytes, header(), &.{record()});
    const offset = 8 + trace.codec.maxSize(s.Header) + 4;
    bytes[offset] = 0;
    bytes[offset + 1] = 0;
    var no_memory: [0]u8 = .{};
    var allocator = std.heap.FixedBufferAllocator.init(&no_memory);
    try std.testing.expectError(error.Truncated, trace.decode(s.ScheduleRecord, allocator.allocator(), encoded, 1));
    try std.testing.expectEqual(@as(usize, 0), allocator.end_index);
}
test "trace decision metadata covers exact architecture synchronization vocabulary" {
    inline for (std.meta.tags(s.TransitionSync)) |sync| {
        var r = record();
        r.kind = .rule_candidate;
        r.rule_id = 0x1234;
        r.selector_id = 0x5678;
        r.sync = sync;
        r.candidate_priority = 255;
        r.candidate_specificity = 3;
        r.authored_order = 9;
        var bytes: [2048]u8 = undefined;
        const encoded = try trace.encode(s.ScheduleRecord, &bytes, header(), &.{r});
        var decoded = try trace.decode(s.ScheduleRecord, a, encoded, 1);
        defer decoded.deinit();
        try std.testing.expectEqualDeep(r, decoded.records[0]);
    }
    try std.testing.expect(@sizeOf(s.ScheduleRecord) <= s.max_record_bytes);
    try std.testing.expect(trace.codec.maxSize(s.ScheduleRecord) <= s.max_record_bytes);
}
test "trace JSON missing version and fractional integer forms fail before allocation" {
    var no_memory: [0]u8 = .{};
    var limited = std.heap.FixedBufferAllocator.init(&no_memory);
    try std.testing.expectError(error.MissingField, trace.importJson(s.Input, limited.allocator(), "{\"header\":{},\"records\":[]}", 0));
    try std.testing.expectError(error.InvalidNumber, trace.importJson(s.Input, limited.allocator(), "{\"header\":{\"seed\":1.00000000000000000000000000000000000000000000000001},\"records\":[]}", 0));
    try std.testing.expectError(error.InvalidNumber, trace.importJson(s.Input, limited.allocator(), "{\"header\":{\"seed\":\"1e3\"},\"records\":[]}", 0));
    const json = try trace.exportJson(s.ScheduleRecord, a, header(), &.{record()}, .{});
    defer a.free(json);
    const key = "\"schema_version\": 2,";
    const start = std.mem.indexOf(u8, json, key).?;
    const incomplete = try std.mem.concat(a, u8, &.{ json[0..start], json[start + key.len ..] });
    defer a.free(incomplete);
    try std.testing.expectError(error.MissingField, trace.importJson(s.ScheduleRecord, limited.allocator(), incomplete, 1));
    try std.testing.expectEqual(@as(usize, 0), limited.end_index);
}
test "trace typed integer validation rejects every fractional string form" {
    const json = try trace.exportJson(s.ScheduleRecord, a, header(), &.{record()}, .{});
    defer a.free(json);
    const needle = "\"seed\": \"1161981756646125696\"";
    const start = std.mem.indexOf(u8, json, needle).?;
    for ([_][]const u8{ ".999999999999999999999999999999999999999999999999999999999999999", "1e0", " 1", "+1", "1.000000000000000000000000000000000000000000000000000000000001", "-.0", "0x1" }) |bad| {
        const replacement = try std.fmt.allocPrint(a, "\"seed\": \"{s}\"", .{bad});
        defer a.free(replacement);
        const crafted = try std.mem.concat(a, u8, &.{ json[0..start], replacement, json[start + needle.len ..] });
        defer a.free(crafted);
        var zero: [0]u8 = .{};
        var no_alloc = std.heap.FixedBufferAllocator.init(&zero);
        try std.testing.expectError(error.InvalidNumber, trace.importJson(s.ScheduleRecord, no_alloc.allocator(), crafted, 1));
        try std.testing.expectEqual(@as(usize, 0), no_alloc.end_index);
    }
}

const QueueProbe = struct {
    observations: [16]trace.QueueObservation = undefined,
    epochs: [16]u64 = undefined,
    count: usize = 0,
    points: [64]trace.QueueCheckpoint = undefined,
    point_count: usize = 0,
    invalidations: usize = 0,
    inject_after_pop: ?*trace.Ring(u64, 2) = null,
    injected: bool = false,
    fn observe(raw: *anyopaque, epoch: u64, value: trace.QueueObservation) void {
        const self: *QueueProbe = @ptrCast(@alignCast(raw));
        self.observations[self.count] = value;
        self.epochs[self.count] = epoch;
        self.count += 1;
    }
    fn invalidate(raw: *anyopaque) void {
        const self: *QueueProbe = @ptrCast(@alignCast(raw));
        self.invalidations += 1;
    }
    fn checkpoint(raw: *anyopaque, value: trace.QueueCheckpoint) void {
        const self: *QueueProbe = @ptrCast(@alignCast(raw));
        self.points[self.point_count] = value;
        self.point_count += 1;
        if (value.site == .group_event_pop and value.edge == .after and !self.injected) if (self.inject_after_pop) |ring| {
            self.injected = true;
            std.debug.assert(ring.push(99));
        };
    }
    fn attach(self: *QueueProbe, ring: *trace.Ring(u64, 2)) void {
        ring.public_causal_sink = .{ .context = self, .epoch = 1, .emit = observe, .invalidate = invalidate };
        ring.offline_causal_hooks = .{ .context = self, .epoch = 1, .checkpoint = checkpoint };
    }
};

test "profile5 queue observes real push pop and final empty in checkpoint order" {
    var ring: trace.Ring(u64, 2) = .{};
    var probe: QueueProbe = .{};
    probe.attach(&ring);
    try std.testing.expect(ring.push(17));
    try std.testing.expectEqual(@as(?u64, 17), ring.pop());
    try std.testing.expectEqual(@as(?u64, null), ring.pop());
    try std.testing.expectEqual(@as(usize, 3), probe.count);
    try std.testing.expectEqualDeep(trace.QueueObservation{ .push = .{ .enabled = true, .head_before = 0, .tail_acquired = 0, .head_after = 1, .accepted = true } }, probe.observations[0]);
    try std.testing.expectEqualDeep(trace.QueueObservation{ .pop = .{ .tail_before = 0, .head_acquired = 1, .tail_after = 1, .present = true } }, probe.observations[1]);
    try std.testing.expectEqualDeep(trace.QueueObservation{ .pop = .{ .tail_before = 1, .head_acquired = 1, .tail_after = 1, .present = false } }, probe.observations[2]);
    const sites = [_]trace.QueueSite{ .group_event_space, .group_event_publish, .group_event_pop, .group_event_return, .group_event_pop };
    const values = [_]u64{ 0, 1, 1, 1, 1 };
    try std.testing.expectEqual(@as(usize, 10), probe.point_count);
    for (sites, values, 0..) |site, value, i| {
        const before = probe.points[i * 2];
        const after = probe.points[i * 2 + 1];
        try std.testing.expectEqual(site, before.site);
        try std.testing.expectEqual(site, after.site);
        try std.testing.expectEqual(.before, before.edge);
        try std.testing.expectEqual(.after, after.edge);
        try std.testing.expectEqual(@as(u64, 0), after.index);
        try std.testing.expectEqual(@as(u64, 1), after.generation);
        try std.testing.expectEqual(value, after.value);
    }
    try std.testing.expectEqualSlices(u64, &.{ 1, 1, 1 }, probe.epochs[0..probe.count]);
    try std.testing.expectEqual(@as(usize, 0), probe.invalidations);
}

test "profile5 queue retains empty acquire before a later real publication" {
    var ring: trace.Ring(u64, 2) = .{};
    var probe: QueueProbe = .{ .inject_after_pop = &ring };
    probe.attach(&ring);
    // The hook performs a genuine push AFTER the exact head.acquire returns0.
    // The pop must remain empty and its evidence must retain that original0.
    try std.testing.expectEqual(@as(?u64, null), ring.pop());
    try std.testing.expectEqual(@as(u64, 1), ring.head.load(.monotonic));
    try std.testing.expectEqualDeep(trace.QueueObservation{ .pop = .{ .tail_before = 0, .head_acquired = 0, .tail_after = 0, .present = false } }, probe.observations[1]);
    try std.testing.expectEqual(@as(?u64, 99), ring.pop());
    try std.testing.expectEqual(@as(u64, 1), probe.observations[2].pop.head_acquired);
}

test "profile5 queue full disabled reset and wrap preserve actual engine outcomes" {
    var ring: trace.Ring(u64, 2) = .{};
    var probe: QueueProbe = .{};
    probe.attach(&ring);
    try std.testing.expect(ring.push(1));
    try std.testing.expect(ring.push(2));
    try std.testing.expect(!ring.push(3));
    try std.testing.expectEqualDeep(trace.QueueObservation{ .push = .{ .enabled = true, .head_before = 2, .tail_acquired = 0 } }, probe.observations[2]);
    try std.testing.expectEqual(@as(u64, 1), ring.lost.load(.monotonic));
    try std.testing.expectEqual(@as(?u64, 1), ring.pop());
    try std.testing.expectEqual(@as(?u64, 2), ring.pop());
    ring.setEnabled(false);
    const points_before = probe.point_count;
    try std.testing.expect(!ring.push(4));
    try std.testing.expectEqual(points_before, probe.point_count);
    try std.testing.expectEqualDeep(trace.QueueObservation{ .push = .{ .enabled = false } }, probe.observations[5]);
    try ring.resetQuiescent(2);
    try std.testing.expectEqual(@as(usize, 4), probe.invalidations);
    try std.testing.expectEqual(@as(u64, 2), ring.reset_epoch.load(.monotonic));
    try std.testing.expectError(error.IncompleteTrace, ring.requireComplete());

    var wrapping: trace.Ring(u64, 2) = .{};
    var wrap_probe: QueueProbe = .{};
    wrap_probe.attach(&wrapping);
    wrapping.head.store(std.math.maxInt(u64), .monotonic);
    wrapping.tail.store(std.math.maxInt(u64), .monotonic);
    try std.testing.expect(wrapping.push(55));
    try std.testing.expectEqual(@as(?u64, 0), wrap_probe.observations[0].push.head_after);
    try std.testing.expectEqual(@as(?u64, 55), wrapping.pop());
    try std.testing.expectEqual(@as(usize, 2), wrap_probe.invalidations);
    try std.testing.expectEqual(@as(u64, 0), wrapping.head.load(.monotonic));
    try std.testing.expectEqual(@as(u64, 0), wrapping.tail.load(.monotonic));
}

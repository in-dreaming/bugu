const std = @import("std");
const streaming = @import("sme-streaming");
const stream = streaming.stream;
const opus = @import("sme-opus");
const indexer = @import("sme-stream-index");
const fixtures = @import("sme-opus-fixtures");
const t = std.testing;

fn profile() streaming.StreamCapacityProfile {
    return .{ .max_streams = 2, .job_capacity = 2, .completion_capacity = 2, .ring_frames = 1024, .decode_chunk_frames = 128, .critical_frames = 64, .low_frames = 256, .high_frames = 768, .max_encoded_chunk_bytes = 65536 };
}
const Memory = struct {
    bytes: []const u8,
    reads: usize = 0,
    fn read(raw: *anyopaque, offset: u64, bytes: []u8) opus.Error!void {
        const self: *Memory = @ptrCast(@alignCast(raw));
        self.reads += 1;
        if (offset > self.bytes.len or bytes.len > self.bytes.len - offset) return error.TruncatedContainer;
        @memcpy(bytes, self.bytes[@intCast(offset)..][0..bytes.len]);
    }
    fn descriptor(self: *Memory, index: *const indexer.Index) streaming.Asset.Descriptor {
        return .{
            .sound_index = 0,
            .sound = .{ .key = .{ .id = 11 }, .storage = .streaming, .layout = index.info.layout, .channels = index.info.channels, .channel_mask = index.info.channel_mask, .frames = index.info.audible_frames, .blob_length = self.bytes.len, .audio_hash = index.encoded_hash, .chunks = .{ .count = @intCast(index.chunks.len) }, .seeks = .{ .count = @intCast(index.seeks.len) } },
            .codec = index.info.codec(@splat(1)),
            .chunks = index.chunks,
            .seeks = index.seeks,
            .source = .{ .context = self, .length = self.bytes.len, .read_at = read },
        };
    }
};
const Capture = struct {
    facts: [16]stream.ServiceExclusion = undefined,
    count: usize = 0,
    points: [64]stream.OfflineCheckpoint = undefined,
    point_attempt_counts: [64]usize = undefined,
    point_count: usize = 0,
    closes: [8]stream.readiness_observation.StreamCloseRead = undefined,
    close_count: usize = 0,
    overflows: usize = 0,
    token_kinds: [16]stream.ServiceClaimKind = undefined,
    token_count: usize = 0,
    next_token: u64 = 17,
    attempts: [16]stream.ServiceClaimAttempt = undefined,
    attempt_count: usize = 0,
    releases: [8]stream.ServiceWorkerRelease = undefined,
    release_count: usize = 0,
    fn emit(raw: *anyopaque, fact: stream.ServiceExclusion) void {
        const self: *Capture = @ptrCast(@alignCast(raw));
        self.facts[self.count] = fact;
        self.count += 1;
    }
    fn overflow(raw: *anyopaque) void {
        const self: *Capture = @ptrCast(@alignCast(raw));
        self.overflows += 1;
    }
    fn witness(self: *Capture) stream.ServiceExclusionWitness {
        return .{ .sink = .{ .context = self, .emit = emit, .overflow = overflow } };
    }
    fn token(raw: *anyopaque, kind: stream.ServiceClaimKind) u64 {
        const self: *Capture = @ptrCast(@alignCast(raw));
        self.token_kinds[self.token_count] = kind;
        self.token_count += 1;
        const result = self.next_token;
        self.next_token += 1;
        return result;
    }
    fn attempt(raw: *anyopaque, fact: stream.ServiceClaimAttempt) void {
        const self: *Capture = @ptrCast(@alignCast(raw));
        self.attempts[self.attempt_count] = fact;
        self.attempt_count += 1;
    }
    fn tokenWitness(self: *Capture) stream.ServiceExclusionWitness {
        return .{ .sink = .{ .context = self, .emit = emit, .overflow = overflow, .claim_token = token, .claim_attempt = attempt } };
    }
    fn workerRelease(raw: *anyopaque, value: stream.ServiceWorkerRelease) void {
        const self: *Capture = @ptrCast(@alignCast(raw));
        self.releases[self.release_count] = value;
        self.release_count += 1;
    }
    fn releaseWitness(self: *Capture) stream.ServiceExclusionWitness {
        var result = self.tokenWitness();
        result.sink.worker_release = workerRelease;
        return result;
    }
    fn checkpoint(raw: *anyopaque, point: stream.OfflineCheckpoint) void {
        const self: *Capture = @ptrCast(@alignCast(raw));
        switch (point.site) {
            .worker_claim, .worker_idle, .stream_close_claim, .stream_close_pending, .stream_close_visibility, .stream_close_idle, .service_prepare_claim, .service_prepare_idle, .worker_release_progress, .control_release_progress => {},
            else => return,
        }
        self.points[self.point_count] = point;
        self.point_attempt_counts[self.point_count] = self.attempt_count;
        self.point_count += 1;
    }
    fn clock(_: *anyopaque, _: stream.WorkerClockStage, _: u64) stream.OfflineClockSample {
        return .{ .value = 0, .available = false };
    }
    fn lifecycle(raw: *anyopaque, read: stream.readiness_observation.LifecycleRead) u64 {
        const self: *Capture = @ptrCast(@alignCast(raw));
        if (read == .close) {
            self.closes[self.close_count] = read.close;
            self.close_count += 1;
        }
        return 1;
    }
};

test "service exclusion observes actual preparation pending close Worker and accepted close" {
    var index = try indexer.build(t.allocator, fixtures.cases[0].encoded, .{ .interval_frames = 4800, .target_chunk_bytes = 1024, .max_chunk_bytes = 65536 });
    defer index.deinit();
    var memory: Memory = .{ .bytes = fixtures.cases[0].encoded };
    const descriptor = memory.descriptor(&index);
    const service = try streaming.Service.create(t.allocator, profile());
    defer service.destroy() catch unreachable;
    var capture: Capture = .{};
    var witness = capture.witness();
    service.public_causal_exclusion = &witness;
    service.offline_causal_replay = .{ .context = &capture, .checkpoint = Capture.checkpoint, .clock = Capture.clock };
    service.readiness_lifecycle_sink = .{ .context = &capture, .emit = Capture.lifecycle };
    defer {
        service.public_causal_exclusion = null;
        service.offline_causal_replay = null;
        service.readiness_lifecycle_sink = null;
    }
    var asset = try service.prepareAsset(descriptor);
    try t.expect(memory.reads != 0);
    const handle = try service.open(&asset, .{ .generation = 1, .transport_epoch = 1, .group = 21, .layer = 31 });
    const job = (try service.request(handle)).?;
    try t.expectError(error.DrainPending, service.closeObserved(handle, 41));
    const pending = capture.closes[0].pending_job.?;
    try t.expect(capture.closes[0].pending_job_reached and capture.closes[0].worker_idle_published);
    try t.expect(!capture.closes[0].returned and capture.closes[0].visibility_refs == null);
    try t.expectEqual(@as(?u64, job), try service.workerOne());
    // Completion does not clear Control's pending owner.
    try t.expectError(error.DrainPending, service.closeObserved(handle, 41));
    try t.expectEqual(@as(?u16, pending), capture.closes[1].pending_job);
    try service.cancel(handle);
    const accepted = (try service.acceptCompleted(.{ .accepted_control_frame = 0, .control_tick = 1, .input_order = 0 })).?;
    try t.expect(accepted.stale);
    try service.closeObserved(handle, 41);
    try t.expect(capture.closes[2].returned and capture.closes[2].pending_job == null);
    try t.expectEqual(@as(usize, 5), capture.count);
    for (capture.facts[0..capture.count], 1..) |fact, ticket| try t.expectEqual(@as(u64, @intCast(ticket)), fact.ticket);
    try t.expectEqualDeep(descriptor.sound.audio_hash, capture.facts[0].owner.prepare_asset.encoded_hash);
    try t.expectEqual(descriptor.sound.key.id, capture.facts[0].owner.prepare_asset.asset);
    try t.expectEqualDeep(handle, capture.facts[1].owner.stream_close.handle);
    try t.expectEqual(@as(u64, 41), capture.facts[1].owner.stream_close.parent_attempt);
    try t.expectEqual(job, capture.facts[2].owner.worker.job);
    const expected_sites = [_]stream.OfflineSite{ .service_prepare_claim, .service_prepare_idle, .stream_close_claim, .stream_close_pending, .stream_close_idle, .worker_claim, .worker_idle, .stream_close_claim, .stream_close_pending, .stream_close_idle, .stream_close_claim, .stream_close_pending, .stream_close_visibility, .stream_close_idle };
    try t.expectEqual(expected_sites.len * 2, capture.point_count);
    for (expected_sites, 0..) |site, i| {
        try t.expectEqual(site, capture.points[2 * i].site);
        try t.expectEqual(site, capture.points[2 * i + 1].site);
        try t.expectEqual(stream.OfflineEdge.before, capture.points[2 * i].edge);
        try t.expectEqual(stream.OfflineEdge.after, capture.points[2 * i + 1].edge);
    }
    try t.expectEqual(@as(u64, pending) + 1, capture.points[7].value);
    try t.expectEqual(@as(u64, pending) + 1, capture.points[17].value);
    try t.expectEqual(@as(u64, 0), capture.points[23].value);
    try t.expectEqual(@as(u64, 0), capture.points[25].value);
    try t.expectEqual(@as(u64, handle.index), capture.points[25].index);
    try t.expectEqual(handle.generation, capture.points[25].generation);
    try t.expectEqual(@as(usize, 0), capture.overflows);
    try t.expect(!service.worker_busy.load(.acquire));
}

test "service exclusion overflow permanently fails observation but preserves original empty Worker return" {
    const service = try streaming.Service.create(t.allocator, profile());
    defer service.destroy() catch unreachable;
    var capture: Capture = .{};
    var witness = capture.witness();
    witness.last_ticket = std.math.maxInt(u64) - 1;
    service.public_causal_exclusion = &witness;
    defer service.public_causal_exclusion = null;
    for (0..3) |_| {
        try t.expect((try service.workerOne()) == null);
        try t.expect(!service.worker_busy.load(.acquire));
    }
    try t.expectEqual(@as(usize, 1), capture.count);
    try t.expectEqual(std.math.maxInt(u64), capture.facts[0].ticket);
    try t.expectEqual(std.math.maxInt(u64), witness.last_ticket);
    try t.expectEqual(@as(usize, 1), capture.overflows);
    try t.expect(witness.overflowed);
}

test "service exclusion failed preparation releases one real scope with unchanged error" {
    var index = try indexer.build(t.allocator, fixtures.cases[0].encoded, .{ .interval_frames = 4800, .target_chunk_bytes = 1024, .max_chunk_bytes = 65536 });
    defer index.deinit();
    var memory: Memory = .{ .bytes = fixtures.cases[0].encoded };
    var descriptor = memory.descriptor(&index);
    descriptor.sound.frames = 0;
    const service = try streaming.Service.create(t.allocator, profile());
    defer service.destroy() catch unreachable;
    try t.expectError(error.InvalidStreamAsset, service.prepareAsset(descriptor));
    var capture: Capture = .{};
    var witness = capture.witness();
    service.public_causal_exclusion = &witness;
    defer service.public_causal_exclusion = null;
    try t.expectError(error.InvalidStreamAsset, service.prepareAsset(descriptor));
    try t.expect(!service.worker_busy.load(.acquire));
    try t.expectEqual(@as(usize, 1), capture.count);
    try t.expectEqual(@as(u64, 1), capture.facts[0].ticket);
    try t.expectEqual(descriptor.sound.key.id, capture.facts[0].owner.prepare_asset.asset);
}

test "service exclusion claim tokens describe all three actual CAS paths before offline after" {
    if (!stream.supports_causal_claim_tokens) return error.SkipZigTest;
    var index = try indexer.build(t.allocator, fixtures.cases[0].encoded, .{ .interval_frames = 4800, .target_chunk_bytes = 1024, .max_chunk_bytes = 65536 });
    defer index.deinit();
    var memory: Memory = .{ .bytes = fixtures.cases[0].encoded };
    const descriptor = memory.descriptor(&index);
    const service = try streaming.Service.create(t.allocator, profile());
    defer service.destroy() catch unreachable;
    var capture: Capture = .{};
    var witness = capture.tokenWitness();
    service.public_causal_exclusion = &witness;
    service.offline_causal_replay = .{ .context = &capture, .checkpoint = Capture.checkpoint, .clock = Capture.clock };
    service.readiness_lifecycle_sink = .{ .context = &capture, .emit = Capture.lifecycle };
    defer {
        service.public_causal_exclusion = null;
        service.offline_causal_replay = null;
        service.readiness_lifecycle_sink = null;
    }
    _ = try service.prepareAsset(descriptor);
    const handle: stream.Handle = .{ .index = 0, .generation = 1 };
    try t.expectError(error.StaleStream, service.closeObserved(handle, 41));
    try t.expect((try service.workerOne()) == null);
    try t.expectEqual(@as(usize, 3), capture.token_count);
    try t.expectEqual(@as(usize, 3), capture.attempt_count);
    try t.expectEqual(@as(usize, 3), capture.count);
    try t.expectEqualDeep(stream.ServiceClaimKind{ .prepare_asset = .{ .sound_index = descriptor.sound_index, .asset = descriptor.sound.key.id, .encoded_hash = descriptor.sound.audio_hash } }, capture.attempts[0].kind);
    try t.expectEqualDeep(stream.ServiceClaimKind{ .stream_close = .{ .handle = handle, .parent_attempt = 41 } }, capture.attempts[1].kind);
    try t.expect(capture.attempts[2].kind == .worker);
    for (capture.attempts[0..capture.attempt_count], 0..) |attempt, i| {
        try t.expectEqualDeep(capture.token_kinds[i], attempt.kind);
        try t.expectEqual(@as(u64, @intCast(17 + i)), attempt.token);
        try t.expectEqual(@as(u64, 0), attempt.observed);
        try t.expectEqual(@as(u64, @intCast(i + 1)), capture.facts[i].ticket);
    }
    var after_count: usize = 0;
    for (capture.points[0..capture.point_count], 0..) |point, i| {
        if (point.edge != .after) continue;
        switch (point.site) {
            .service_prepare_claim, .stream_close_claim, .worker_claim => {},
            else => continue,
        }
        after_count += 1;
        try t.expectEqual(after_count, capture.point_attempt_counts[i]);
        try t.expectEqual(@as(u64, 0), point.value);
    }
    try t.expectEqual(@as(usize, 3), after_count);
    try t.expectEqual(@as(?bool, false), capture.closes[0].worker_busy);
    try t.expect(capture.closes[0].worker_idle_published);
    try t.expectEqual(@as(usize, 0), capture.overflows);
    try t.expect(!service.worker_busy.load(.acquire));
}

test "service exclusion zero claim token fails recording but still acquires and releases" {
    if (!stream.supports_causal_claim_tokens) return error.SkipZigTest;
    const service = try streaming.Service.create(t.allocator, profile());
    defer service.destroy() catch unreachable;
    var capture: Capture = .{ .next_token = 0 };
    var witness = capture.tokenWitness();
    service.public_causal_exclusion = &witness;
    defer service.public_causal_exclusion = null;
    try t.expect((try service.workerOne()) == null);
    try t.expectEqual(@as(usize, 1), capture.overflows);
    try t.expectEqual(@as(usize, 1), capture.attempt_count);
    try t.expectEqual(@as(u64, 1), capture.attempts[0].token);
    try t.expectEqual(@as(u64, 0), capture.attempts[0].observed);
    try t.expectEqual(@as(usize, 1), capture.count);
    try t.expectEqual(@as(u64, 1), capture.facts[0].ticket);
    try t.expect(!service.worker_busy.load(.acquire));
}

test "service exclusion unsupported token hooks preserve the original bool backend" {
    if (stream.supports_causal_claim_tokens) return error.SkipZigTest;
    const service = try streaming.Service.create(t.allocator, profile());
    defer service.destroy() catch unreachable;
    try t.expectEqual(@sizeOf(std.atomic.Value(bool)), @sizeOf(@TypeOf(service.worker_busy)));
    var capture: Capture = .{};
    var witness = capture.tokenWitness();
    service.public_causal_exclusion = &witness;
    defer service.public_causal_exclusion = null;
    try t.expect((try service.workerOne()) == null);
    try t.expectEqual(@as(usize, 1), capture.overflows);
    try t.expectEqual(@as(usize, 0), capture.token_count);
    try t.expectEqual(@as(usize, 0), capture.attempt_count);
    try t.expectEqual(@as(usize, 1), capture.count);
    try t.expect(!service.worker_busy.load(.acquire));
    service.worker_busy.store(true, .release);
    try t.expectError(error.WorkerBusy, service.workerOne());
    try t.expect(service.worker_busy.load(.acquire));
    try t.expectEqual(@as(usize, 2), capture.overflows);
    try t.expectEqual(@as(usize, 1), capture.count);
    service.worker_busy.store(false, .release);
}

const Gate = struct {
    stage: stream.WorkerStage,
    entered: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
    fn hook(raw: *anyopaque, stage: stream.WorkerStage, _: u64) void {
        const self: *Gate = @ptrCast(@alignCast(raw));
        if (stage != self.stage) return;
        self.entered.store(true, .release);
        while (!self.release.load(.acquire)) std.Thread.yield() catch {};
    }
    fn wait(self: *Gate) !void {
        for (0..1_000_000) |_| {
            if (self.entered.load(.acquire)) return;
            std.Thread.yield() catch {};
        }
        return error.HookDeadline;
    }
};
const Worker = struct {
    service: *streaming.Service,
    result: anyerror!?u64 = null,
    fn run(self: *Worker) void {
        self.result = self.service.workerOne();
    }
};

// Test-owned barriers pause only the real holder. Production claim callbacks
// above remain nonblocking; the existing offline/stage seams do the waiting.
const ClaimGate = struct {
    const Stage = enum { after_claim, before_idle };
    stage: Stage,
    capture: *Capture,
    entered: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
    fn hold(self: *ClaimGate) void {
        self.entered.store(true, .release);
        while (!self.release.load(.acquire)) std.Thread.yield() catch {};
    }
    fn checkpoint(raw: *anyopaque, point: stream.OfflineCheckpoint) void {
        const self: *ClaimGate = @ptrCast(@alignCast(raw));
        Capture.checkpoint(self.capture, point);
        if (self.stage == .after_claim and point.site == .worker_claim and point.edge == .after and point.value == 0) self.hold();
    }
    fn workerStage(raw: *anyopaque, stage: stream.WorkerStage, _: u64) void {
        const self: *ClaimGate = @ptrCast(@alignCast(raw));
        if (self.stage == .before_idle and stage == .before_idle) self.hold();
    }
    fn wait(self: *ClaimGate) !void {
        for (0..1_000_000) |_| {
            if (self.entered.load(.acquire)) return;
            std.Thread.yield() catch {};
        }
        return error.HookDeadline;
    }
};

test "service exclusion failed CAS records the real holder immediately after claim and before unlock" {
    if (!stream.supports_causal_claim_tokens) return error.SkipZigTest;
    var index = try indexer.build(t.allocator, fixtures.cases[0].encoded, .{ .interval_frames = 4800, .target_chunk_bytes = 1024, .max_chunk_bytes = 65536 });
    defer index.deinit();
    var memory: Memory = .{ .bytes = fixtures.cases[0].encoded };
    const descriptor = memory.descriptor(&index);
    for ([_]ClaimGate.Stage{ .after_claim, .before_idle }) |stage| {
        const service = try streaming.Service.create(t.allocator, profile());
        defer service.destroy() catch unreachable;
        var capture: Capture = .{};
        var witness = capture.tokenWitness();
        var gate: ClaimGate = .{ .stage = stage, .capture = &capture };
        service.public_causal_exclusion = &witness;
        service.offline_causal_replay = .{ .context = &gate, .checkpoint = ClaimGate.checkpoint, .clock = Capture.clock };
        service.readiness_lifecycle_sink = .{ .context = &capture, .emit = Capture.lifecycle };
        service.test_worker_stage_hook = .{ .context = &gate, .call = ClaimGate.workerStage };
        defer {
            service.public_causal_exclusion = null;
            service.offline_causal_replay = null;
            service.readiness_lifecycle_sink = null;
            service.test_worker_stage_hook = null;
        }
        var worker: Worker = .{ .service = service };
        {
            const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
            defer {
                gate.release.store(true, .release);
                thread.join();
            }
            try gate.wait();
            try t.expectEqual(@as(usize, 1), capture.attempt_count);
            try t.expectEqual(@as(u64, 17), capture.attempts[0].token);
            try t.expectEqual(@as(u64, 0), capture.attempts[0].observed);
            try t.expectEqual(@as(u64, if (stage == .after_claim) 0 else 1), witness.last_ticket);
            try t.expectError(error.DrainPending, service.closeObserved(.{ .index = 0, .generation = 1 }, 41));
            try t.expectError(error.WorkerBusy, service.prepareAsset(descriptor));
            try t.expectError(error.WorkerBusy, service.workerOne());
            try t.expectEqual(@as(usize, 4), capture.token_count);
            try t.expectEqual(@as(usize, 4), capture.attempt_count);
            try t.expect(capture.attempts[1].kind == .stream_close);
            try t.expect(capture.attempts[2].kind == .prepare_asset);
            try t.expect(capture.attempts[3].kind == .worker);
            for (capture.attempts[1..4], 0..) |attempt, i| {
                try t.expectEqual(@as(u64, @intCast(18 + i)), attempt.token);
                try t.expectEqual(@as(u64, 17), attempt.observed);
            }
            try t.expectEqual(@as(?bool, true), capture.closes[0].worker_busy);
            try t.expect(!capture.closes[0].worker_idle_published);
            var after_count: usize = 0;
            for (capture.points[0..capture.point_count], 0..) |point, i| {
                if (point.edge != .after) continue;
                switch (point.site) {
                    .worker_claim, .stream_close_claim, .service_prepare_claim => {},
                    else => continue,
                }
                after_count += 1;
                try t.expectEqual(after_count, capture.point_attempt_counts[i]);
                try t.expectEqual(@as(u64, if (after_count == 1) 0 else 1), point.value);
            }
            try t.expectEqual(@as(usize, 4), after_count);
            try t.expect(service.worker_busy.load(.acquire));
            try t.expectEqual(@as(usize, 0), capture.count);
            try t.expectEqual(@as(u64, if (stage == .after_claim) 0 else 1), witness.last_ticket);
        }
        try t.expect((try worker.result) == null);
        try t.expectEqual(@as(usize, 1), capture.count);
        try t.expectEqual(@as(u64, 1), capture.facts[0].ticket);
        try t.expectEqual(@as(u64, 1), witness.last_ticket);
        try t.expectEqual(@as(usize, 0), capture.overflows);
        try t.expect(!service.worker_busy.load(.acquire));
        try t.expectEqual(@as(usize, 0), memory.reads);
    }
}

test "service exclusion actual busy rejection never takes a ticket or releases the Worker claim" {
    var index = try indexer.build(t.allocator, fixtures.cases[0].encoded, .{ .interval_frames = 4800, .target_chunk_bytes = 1024, .max_chunk_bytes = 65536 });
    defer index.deinit();
    var memory: Memory = .{ .bytes = fixtures.cases[0].encoded };
    const descriptor = memory.descriptor(&index);
    const service = try streaming.Service.create(t.allocator, profile());
    defer service.destroy() catch unreachable;
    var capture: Capture = .{};
    var witness = capture.witness();
    var gate: Gate = .{ .stage = .before_idle };
    service.public_causal_exclusion = &witness;
    service.test_worker_stage_hook = .{ .context = &gate, .call = Gate.hook };
    defer {
        service.public_causal_exclusion = null;
        service.test_worker_stage_hook = null;
    }
    var worker: Worker = .{ .service = service };
    {
        const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
        defer {
            gate.release.store(true, .release);
            thread.join();
        }
        try gate.wait();
        try t.expectError(error.DrainPending, service.closeObserved(.{ .index = 0, .generation = 1 }, 41));
        try t.expectError(error.WorkerBusy, service.prepareAsset(descriptor));
        try t.expectError(error.WorkerBusy, service.workerOne());
        try t.expect(service.worker_busy.load(.acquire));
        try t.expectEqual(@as(usize, 0), capture.count);
    }
    try t.expect((try worker.result) == null);
    try t.expectEqual(@as(usize, 1), capture.count);
    try t.expectEqual(@as(u64, 1), capture.facts[0].ticket);
    try t.expectEqual(@as(u64, 1), witness.last_ticket);
    try t.expect(!service.worker_busy.load(.acquire));
}

test "service exclusion retains the local ticket when a later holder emits first" {
    const service = try streaming.Service.create(t.allocator, profile());
    defer service.destroy() catch unreachable;
    var capture: Capture = .{};
    var witness = capture.witness();
    var gate: Gate = .{ .stage = .after_idle };
    service.public_causal_exclusion = &witness;
    service.test_worker_stage_hook = .{ .context = &gate, .call = Gate.hook };
    defer {
        service.public_causal_exclusion = null;
        service.test_worker_stage_hook = null;
    }
    var worker: Worker = .{ .service = service };
    {
        const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
        defer {
            gate.release.store(true, .release);
            thread.join();
        }
        try gate.wait();
        // This valid index is genuinely unoccupied; the original stale error
        // occurs after a successful busy claim and still executes its release.
        try t.expectError(error.StaleStream, service.closeObserved(.{ .index = 0, .generation = 1 }, 41));
        try t.expectEqual(@as(usize, 1), capture.count);
        try t.expectEqual(@as(u64, 2), capture.facts[0].ticket);
        try t.expect(capture.facts[0].owner == .stream_close);
    }
    try t.expect((try worker.result) == null);
    try t.expectEqual(@as(usize, 2), capture.count);
    try t.expectEqual(@as(u64, 1), capture.facts[1].ticket);
    try t.expect(capture.facts[1].owner == .worker);
    try t.expectEqual(@as(u64, 2), witness.last_ticket);
    try t.expect(!service.worker_busy.load(.acquire));
}

test "real visibility Render obligation clears at admission while close awaits Control acknowledgement" {
    var index = try indexer.build(t.allocator, fixtures.cases[0].encoded, .{});
    defer index.deinit();
    var memory: Memory = .{ .bytes = fixtures.cases[0].encoded };
    const service = try streaming.Service.create(t.allocator, profile());
    defer service.destroy() catch unreachable;
    var capture: Capture = .{};
    var witness = capture.witness();
    service.public_causal_exclusion = &witness;
    service.offline_causal_replay = .{ .context = &capture, .checkpoint = Capture.checkpoint, .clock = Capture.clock };
    service.readiness_lifecycle_sink = .{ .context = &capture, .emit = Capture.lifecycle };
    defer {
        service.public_causal_exclusion = null;
        service.offline_causal_replay = null;
        service.readiness_lifecycle_sink = null;
    }
    var asset = try service.prepareAsset(memory.descriptor(&index));
    try service.attachRuntime();
    try t.expect(!service.hasPendingRenderVisibility());
    const handle = try service.open(&asset, .{ .generation = 1, .transport_epoch = 1, .group = 21, .layer = 31 });
    _ = (try service.request(handle)).?;
    _ = (try service.workerOne()).?;
    // A completed Worker job needs Control acceptance, not a Render gate.
    try t.expect(!service.hasPendingRenderVisibility());
    const accepted = (try service.acceptCompletedWithBatch(.{ .accepted_control_frame = 0, .control_tick = 1, .input_order = 0 }, 1)).?;
    try t.expect(!accepted.stale);
    try t.expect(service.hasPendingRenderVisibility());
    try t.expect(service.pollVisibility() == null);
    try t.expectError(error.DrainPending, service.closeObserved(handle, 41));
    try t.expect(service.hasPendingRenderVisibility());
    _ = (try service.admitPublication(service.publicationFrontier(), 1, 0, 0)).?;
    // Render admission is not Control acknowledgment: the lease is still live.
    try t.expect(!service.hasPendingRenderVisibility());
    try t.expectError(error.DrainPending, service.closeObserved(handle, 42));
    try t.expect(!service.hasPendingRenderVisibility());
    _ = service.pollVisibility().?;
    try t.expect(!service.hasPendingRenderVisibility());
    try service.closeObserved(handle, 43);
    try service.detachRuntimeQuiescent();
    try t.expect(!service.hasPendingRenderVisibility());
    try t.expectEqual(@as(usize, 3), capture.close_count);
    const expected = [_]u64{ 1, 1, 0 };
    for (capture.closes[0..3], 0..) |closed, i| {
        try t.expectEqual(@as(?bool, false), closed.worker_busy);
        try t.expect(closed.pending_job_reached and closed.pending_job == null);
        try t.expectEqual(@as(?u32, @intCast(expected[i])), closed.visibility_refs);
        try t.expectEqual(i == 2, closed.returned);
        if (i < 2) try t.expect(closed.ring_references == null and closed.guard == null);
    }
    var seen: usize = 0;
    for (capture.points[0..capture.point_count], 0..) |point, i| {
        if (point.site != .stream_close_visibility or point.edge != .after) continue;
        try t.expect(seen < expected.len and i != 0);
        try t.expectEqual(stream.OfflineSite.stream_close_visibility, capture.points[i - 1].site);
        try t.expectEqual(stream.OfflineEdge.before, capture.points[i - 1].edge);
        try t.expectEqual(expected[seen], point.value);
        try t.expectEqual(@as(u64, handle.index), point.index);
        try t.expectEqual(handle.generation, point.generation);
        seen += 1;
    }
    try t.expectEqual(expected.len, seen);
    try t.expectEqual(@as(usize, 0), capture.overflows);
}

const ReleaseProgressGate = struct {
    const Stage = enum { after_claim, before_publication, after_publication };
    stage: Stage,
    capture: *Capture,
    entered: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
    fn checkpoint(raw: *anyopaque, point: stream.OfflineCheckpoint) void {
        const self: *ReleaseProgressGate = @ptrCast(@alignCast(raw));
        Capture.checkpoint(self.capture, point);
        const stop = switch (self.stage) {
            .after_claim => point.site == .worker_claim and point.edge == .after and point.value == 0,
            .before_publication => point.site == .worker_release_progress and point.edge == .before,
            .after_publication => point.site == .worker_release_progress and point.edge == .after,
        };
        if (!stop) return;
        self.entered.store(true, .release);
        while (!self.release.load(.acquire)) std.Thread.yield() catch {};
    }
    fn wait(self: *ReleaseProgressGate) !void {
        for (0..1_000_000) |_| {
            if (self.entered.load(.acquire)) return;
            std.Thread.yield() catch {};
        }
        return error.HookDeadline;
    }
};

test "Worker release frontier records actual publication and acquire independently of unlock and emission" {
    if (!stream.supports_causal_claim_tokens) return error.SkipZigTest;
    for ([_]ReleaseProgressGate.Stage{ .after_claim, .before_publication, .after_publication }) |stage| {
        const service = try streaming.Service.create(t.allocator, profile());
        defer service.destroy() catch unreachable;
        var capture: Capture = .{};
        var witness = capture.releaseWitness();
        var gate: ReleaseProgressGate = .{ .stage = stage, .capture = &capture };
        service.public_causal_exclusion = &witness;
        service.offline_causal_replay = .{ .context = &gate, .checkpoint = ReleaseProgressGate.checkpoint, .clock = Capture.clock };
        defer {
            service.public_causal_exclusion = null;
            service.offline_causal_replay = null;
        }
        // Before any actual Worker release, an actual Control read sees zero.
        try t.expectEqual(@as(u64, 0), service.readWorkerReleaseProgress(0));
        var worker: Worker = .{ .service = service };
        {
            const thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
            defer {
                gate.release.store(true, .release);
                thread.join();
            }
            try gate.wait();
            try t.expectEqual(stage == .after_claim, service.worker_busy.load(.acquire));
            try t.expectEqual(@as(usize, if (stage == .after_claim) 0 else 1), capture.count);
            // Even after the store, its observation callback has not run yet.
            try t.expectEqual(@as(usize, 0), capture.release_count);
            if (stage == .after_claim) {
                try t.expectError(error.WorkerBusy, service.workerOne());
                try t.expectEqual(@as(u64, 17), capture.attempts[1].observed);
                try t.expectEqual(@as(usize, 0), capture.release_count);
            }
            const expected: u64 = if (stage == .after_publication) 17 else 0;
            try t.expectEqual(expected, service.readWorkerReleaseProgress(0));
            const read_before = capture.points[capture.point_count - 2];
            const read_after = capture.points[capture.point_count - 1];
            try t.expectEqualDeep(stream.OfflineCheckpoint{ .site = .control_release_progress, .edge = .before }, read_before);
            try t.expectEqualDeep(stream.OfflineCheckpoint{ .site = .control_release_progress, .edge = .after, .value = expected }, read_after);
        }
        try t.expect((try worker.result) == null);
        try t.expectEqual(@as(usize, 1), capture.count);
        try t.expectEqual(@as(usize, 1), capture.release_count);
        try t.expectEqualDeep(stream.ServiceWorkerRelease{ .token = 17, .ticket = 1 }, capture.releases[0]);
        try t.expectEqual(@as(u64, 17), service.readWorkerReleaseProgress(0));
        try t.expect(!service.worker_busy.load(.acquire));
        var publications: usize = 0;
        for (capture.points[0..capture.point_count]) |point| {
            if (point.site != .worker_release_progress) continue;
            try t.expectEqual(@as(u64, 17), point.index);
            try t.expectEqual(@as(u64, 1), point.generation);
            try t.expectEqual(@as(u64, 17), point.value);
            try t.expectEqual(if (publications == 0) stream.OfflineEdge.before else stream.OfflineEdge.after, point.edge);
            publications += 1;
        }
        try t.expectEqual(@as(usize, 2), publications);
        try t.expectEqual(@as(usize, 0), capture.overflows);
    }
}

test "legacy exclusion sink does not publish or read a Worker release frontier" {
    const service = try streaming.Service.create(t.allocator, profile());
    defer service.destroy() catch unreachable;
    var capture: Capture = .{};
    var witness = capture.witness();
    service.public_causal_exclusion = &witness;
    service.offline_causal_replay = .{ .context = &capture, .checkpoint = Capture.checkpoint, .clock = Capture.clock };
    defer {
        service.public_causal_exclusion = null;
        service.offline_causal_replay = null;
    }
    try t.expect((try service.workerOne()) == null);
    try t.expectEqual(@as(u64, 0), service.readWorkerReleaseProgress(0));
    try t.expectEqual(@as(usize, 1), capture.count);
    try t.expectEqual(@as(usize, 0), capture.release_count);
    for (capture.points[0..capture.point_count]) |point| {
        try t.expect(point.site != .worker_release_progress and point.site != .control_release_progress);
    }
    try t.expectEqual(@as(usize, 0), capture.overflows);
}

const LiveClaimProbe = struct {
    service: *streaming.Service,
    live: bool,
    entered: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    abort: std.atomic.Value(bool) = .init(false),
    scans: std.atomic.Value(u64) = .init(0),
    result: ?streaming.Service.LiveWorkerOutcomeV1 = null,
    failure: ?anyerror = null,
    fn wait(self: *LiveClaimProbe, comptime field: []const u8) bool {
        const began = std.Io.Clock.awake.now(t.io);
        while (!@field(self, field).load(.acquire)) {
            if (self.abort.load(.acquire)) return false;
            if (began.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 5 * std.time.ns_per_s) {
                self.abort.store(true, .release);
                return false;
            }
            std.atomic.spinLoopHint();
        }
        return true;
    }
    fn checkpoint(raw: *anyopaque, point: stream.OfflineCheckpoint) void {
        const self: *LiveClaimProbe = @ptrCast(@alignCast(raw));
        if (point.site == .worker_scan) _ = self.scans.fetchAdd(1, .monotonic);
        if (point.site != .stream_close_claim or point.edge != .after or point.value != 0 or self.entered.swap(true, .acq_rel)) return;
        _ = self.wait("done");
    }
    fn run(self: *LiveClaimProbe) void {
        defer self.done.store(true, .release);
        if (!self.wait("entered")) return;
        if (self.live) {
            self.result = self.service.workerOneLiveV1() catch |err| {
                self.failure = err;
                return;
            };
        } else {
            const value = self.service.workerOne() catch |err| {
                self.failure = err;
                return;
            };
            self.result = .{ .completed = value };
        }
    }
};

test "live worker initial actual Control close claim defers before scanning while ordinary worker remains WorkerBusy" {
    var index = try indexer.build(t.allocator, fixtures.cases[0].encoded, .{ .interval_frames = 4800, .target_chunk_bytes = 1024, .max_chunk_bytes = 65536 });
    defer index.deinit();
    for ([_]bool{ true, false }) |live_mode| {
        var memory: Memory = .{ .bytes = fixtures.cases[0].encoded };
        const service = try streaming.Service.create(t.allocator, profile());
        defer service.destroy() catch unreachable;
        var asset = try service.prepareAsset(memory.descriptor(&index));
        const handle = try service.open(&asset, .{ .generation = 1, .transport_epoch = 1, .group = 21, .layer = 31 });
        const job = (try service.request(handle)).?;
        const pending = service.slots[handle.index].pending_job.?;
        const before_state = service.jobs[pending].state.load(.acquire);
        const before_reads = memory.reads;
        const before_next = service.next_job;
        var probe: LiveClaimProbe = .{ .service = service, .live = live_mode };
        service.offline_causal_replay = .{ .context = &probe, .checkpoint = LiveClaimProbe.checkpoint, .clock = Capture.clock };
        defer service.offline_causal_replay = null;
        const worker = try std.Thread.spawn(.{}, LiveClaimProbe.run, .{&probe});
        // The real Control operation owns the real claim while Worker attempts
        // its original CAS. No busy bit or job state is manufactured.
        const close_result = service.close(handle);
        probe.abort.store(true, .release); // also releases a failed barrier.
        worker.join();
        try t.expectError(error.DrainPending, close_result);
        try t.expect(probe.entered.load(.acquire) and probe.done.load(.acquire));
        try t.expectEqual(@as(u64, 0), probe.scans.load(.acquire));
        try t.expectEqual(before_state, service.jobs[pending].state.load(.acquire));
        try t.expectEqual(before_reads, memory.reads);
        try t.expectEqual(before_next, service.next_job);
        try t.expectEqual(@as(?u16, pending), service.slots[handle.index].pending_job);
        if (live_mode) {
            try t.expect(probe.failure == null);
            const outcome = probe.result orelse return error.MissingLiveWorkerResult;
            try t.expect(outcome == .deferred);
            try t.expect(outcome.deferred.kind == .worker and outcome.deferred.observed != 0);
        } else {
            try t.expectEqual(@as(anyerror, error.WorkerBusy), probe.failure.?);
            try t.expect(probe.result == null);
        }
        service.offline_causal_replay = null;
        // Exclusion release alone is not progress: require the actual queued
        // decoder job to complete, then real cancellation/acceptance/close.
        const completed = try service.workerOneLiveV1();
        try t.expect(completed == .completed);
        try t.expectEqual(@as(?u64, job), completed.completed);
        try service.cancel(handle);
        const accepted = (try service.acceptCompleted(.{ .accepted_control_frame = 0, .control_tick = 1, .input_order = 0 })).?;
        try t.expect(accepted.stale);
        try service.close(handle);
    }
}

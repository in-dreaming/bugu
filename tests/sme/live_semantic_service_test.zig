//! Real decoder/Service invariance under collector-free bounded passive cuts.
//! One test thread owns all roles and sink storage; no synthetic joins or jobs.
const std = @import("std");
const t = std.testing;
const streaming = @import("sme-streaming");
const stream = streaming.stream;
const semantic = stream.live_semantic;
const opus = @import("sme-opus");
const indexer = @import("sme-stream-index");
const fixtures = @import("sme-opus-fixtures");

fn profile() streaming.StreamCapacityProfile {
    return .{ .max_streams = 2, .job_capacity = 2, .completion_capacity = 2, .visibility_capacity = 2, .ring_frames = 1024, .decode_chunk_frames = 128, .critical_frames = 64, .low_frames = 256, .high_frames = 768, .max_encoded_chunk_bytes = 65536 };
}
const Memory = struct {
    bytes: []const u8 = fixtures.cases[0].encoded,
    reads: usize = 0,
    fn read(raw: *anyopaque, offset: u64, destination: []u8) opus.Error!void {
        const self: *Memory = @ptrCast(@alignCast(raw));
        self.reads += 1;
        if (offset > self.bytes.len or destination.len > self.bytes.len - offset) return error.TruncatedContainer;
        @memcpy(destination, self.bytes[@intCast(offset)..][0..destination.len]);
    }
};
const Probe = struct {
    points: [512]semantic.Point = undefined,
    point_count: usize = 0,
    boundaries: [128]semantic.BoundaryPoint = undefined,
    boundary_point_offsets: [128]usize = undefined,
    boundary_count: usize = 0,
    facts: [128]stream.WorkerFact = undefined,
    fact_count: usize = 0,
    sources: [32]stream.SourceFact = undefined,
    source_count: usize = 0,
    lost: bool = false,
    drop: bool = false,
    enable_consume: bool = false,
    consume_ring: ?*streaming.Ring = null,
    consume_points: [2]stream.ConsumedCheckpoint = undefined,
    consume_values: [2]u64 = undefined,
    consume_count: usize = 0,
    fn consumePoint(raw: *anyopaque, value: stream.ConsumedCheckpoint) void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        if (self.consume_count >= self.consume_points.len) {
            self.lost = true;
            return;
        }
        self.consume_points[self.consume_count] = value;
        self.consume_values[self.consume_count] = self.consume_ring.?.consumed.load(.acquire);
        self.consume_count += 1;
    }
    fn hooks(self: *Probe) stream.LiveSemanticHooks {
        return .{ .cuts = .{ .context = self, .point = point, .boundary = boundary }, .worker_facts = .{ .context = self, .emit = fact }, .source = .{ .context = self, .emit = source }, .consume = if (self.enable_consume) .{ .context = self, .checkpoint = consumePoint } else null };
    }
    fn point(raw: *anyopaque, value: semantic.Point) void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        if (self.drop or self.point_count == self.points.len) {
            self.lost = true;
            return;
        }
        self.points[self.point_count] = value;
        self.point_count += 1;
    }
    fn boundary(raw: *anyopaque, value: semantic.BoundaryPoint) void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        if (self.drop or self.boundary_count == self.boundaries.len) {
            self.lost = true;
            return;
        }
        self.boundaries[self.boundary_count] = value;
        self.boundary_point_offsets[self.boundary_count] = self.point_count;
        self.boundary_count += 1;
    }
    fn fact(raw: *anyopaque, value: stream.WorkerFact) void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        if (self.drop or self.fact_count == self.facts.len) {
            self.lost = true;
            return;
        }
        self.facts[self.fact_count] = value;
        self.fact_count += 1;
    }
    fn source(raw: *anyopaque, value: stream.SourceFact) void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        if (self.drop or self.source_count == self.sources.len) {
            self.lost = true;
            return;
        }
        self.sources[self.source_count] = value;
        self.source_count += 1;
    }
    fn boundaryPoints(self: *const Probe, site: semantic.Boundary) ![]const semantic.Point {
        var begin: ?usize = null;
        var end: ?usize = null;
        for (self.boundaries[0..self.boundary_count], 0..) |value, index| {
            if (value.site != site) continue;
            if (value.edge == .before) {
                try t.expect(begin == null and end == null);
                begin = self.boundary_point_offsets[index];
            } else {
                try t.expect(begin != null and end == null);
                end = self.boundary_point_offsets[index];
            }
        }
        try t.expect(begin != null and end != null);
        return self.points[begin.?..end.?];
    }
    fn expectScan(self: *const Probe, boundary_site: semantic.Boundary, point_site: semantic.Site, role: semantic.Role, states: []const stream.observation.JobState) !void {
        const points = try self.boundaryPoints(boundary_site);
        try t.expectEqual(states.len * 2, points.len);
        for (states, 0..) |state, index| {
            try t.expectEqualDeep(semantic.Point{ .role = role, .site = point_site, .edge = .before, .index = index }, points[index * 2]);
            try t.expectEqualDeep(semantic.Point{ .role = role, .site = point_site, .edge = .after, .index = index, .value = @intFromEnum(state) }, points[index * 2 + 1]);
        }
    }
};
const Outcome = struct { job: u64, hash: [32]u8, first_sample: u32, source_reads: usize, accepted: u64 };
fn exercise(probe: ?*Probe, offline_clock: ?*semantic.OfflineClock) !Outcome {
    var memory: Memory = .{};
    var index = try indexer.build(t.allocator, memory.bytes, .{ .interval_frames = 4800, .target_chunk_bytes = 1024, .max_chunk_bytes = 65536 });
    defer index.deinit();
    const service = try streaming.Service.create(t.allocator, profile());
    defer service.destroy() catch unreachable;
    // Null raw clock is a genuine source configuration, not expected throughput.
    service.clock = null;
    var hooks: ?stream.LiveSemanticHooks = null;
    if (probe) |sink| {
        var binding = sink.hooks();
        binding.clock = offline_clock;
        if (offline_clock != null) try service.attachLiveSemanticReplayQuiescent(binding) else try service.attachLiveSemanticQuiescent(binding);
        hooks = binding;
    }
    defer if (hooks) |binding| service.detachLiveSemanticQuiescent(binding) catch unreachable;
    var asset = try service.prepareAsset(.{
        .sound_index = 0,
        .sound = .{ .key = .{ .id = 11 }, .storage = .streaming, .layout = index.info.layout, .channels = index.info.channels, .channel_mask = index.info.channel_mask, .frames = index.info.audible_frames, .blob_length = memory.bytes.len, .audio_hash = index.encoded_hash, .chunks = .{ .count = @intCast(index.chunks.len) }, .seeks = .{ .count = @intCast(index.seeks.len) } },
        .codec = index.info.codec(@splat(1)),
        .chunks = index.chunks,
        .seeks = index.seeks,
        .source = .{ .context = &memory, .length = memory.bytes.len, .read_at = Memory.read },
    });
    defer {
        asset.retire();
        std.debug.assert(asset.canDestroy());
    }
    // A synchronous loader wrapper must never escape with its stack context.
    try t.expect(asset.source.context == @as(*anyopaque, @ptrCast(&memory)) and asset.source.read_at == Memory.read);
    try service.attachRuntime();
    defer service.detachRuntimeQuiescent() catch unreachable;
    const handle = try service.open(&asset, .{ .generation = 1, .transport_epoch = 1, .group = 21, .layer = 31 });
    defer service.close(handle) catch unreachable;
    const pcm = try service.ringFor(handle);
    try t.expect(pcm.order_control == null and pcm.order_render == null);
    if (probe) |sink| sink.consume_ring = pcm;
    try t.expect((pcm.consume_observer != null) == (probe != null and probe.?.enable_consume));
    try t.expect(service.prerequisite_order == null and service.offline_causal_replay == null and !service.replay_mode);
    const job = (try service.request(handle)).?;
    try t.expectEqual(job, (try service.workerOne()).?);
    var attempt: stream.LiveAcceptanceAttemptV1 = undefined;
    const accepted = (try service.acceptCompletedLiveV1(.{ .accepted_control_frame = 0, .control_tick = 1, .input_order = 0 }, 1, &attempt)).?;
    try t.expectEqual(job, accepted.input.payload.worker.job);
    try t.expectEqual(@as(u64, 0), attempt.cut.?.frame);
    service.beginRenderGate(1, 0);
    const frontier = service.publicationFrontier();
    try t.expectEqual(@as(u64, 1), frontier);
    const admission = (try service.admitPublication(frontier, 1, 0, 0)).?;
    var sample: [1]f32 = undefined;
    try t.expect(pcm.peek(0, 0, &sample));
    pcm.consume();
    service.endRenderSpan(1);
    try t.expectEqual(@as(u64, 1), pcm.control_consumed.load(.acquire));
    try t.expectEqualDeep(admission, service.pollVisibility().?);
    try service.cancel(handle);
    return .{ .job = job, .hash = accepted.input.payload.worker.content_hash, .first_sample = @bitCast(sample[0]), .source_reads = memory.reads, .accepted = service.accepted_count };
}

test "collector-free semantic hooks preserve real selection source reads PCM and visibility even when sink drops" {
    const plain = try exercise(null, null);
    var recorded: Probe = .{};
    try t.expectEqualDeep(plain, try exercise(&recorded, null));
    try t.expect(!recorded.lost);
    var dropped: Probe = .{ .drop = true };
    try t.expectEqualDeep(plain, try exercise(&dropped, null));
    try t.expect(dropped.lost);
    try t.expect(recorded.point_count > 0 and recorded.boundary_count > 0 and recorded.fact_count > 0);
    var saw_odd = false;
    var saw_frame = false;
    var saw_even = false;
    var saw_ack = false;
    for (recorded.points[0..recorded.point_count]) |point| {
        try t.expect(semantic.allowedPoint(point));
        try t.expect(point.site != .service_readiness_job);
        if (point.edge != .after) continue;
        switch (point.site) {
            .service_render_sequence_odd => {
                saw_odd = true;
                try t.expectEqual(@as(?u64, 1), point.value);
            },
            .service_stream_observation_frame => {
                saw_frame = true;
                try t.expectEqual(@as(?u64, 1), point.value);
            },
            .service_render_sequence_even => {
                saw_even = true;
                try t.expectEqual(@as(?u64, 2), point.value);
            },
            .service_visibility_ack => saw_ack = true,
            else => {},
        }
    }
    try t.expect(saw_odd and saw_frame and saw_even and saw_ack);
    try recorded.expectScan(.service_worker_scan, .service_worker_scan, .worker, &.{ .queued, .free });
    try recorded.expectScan(.service_acceptance_scan, .service_acceptance_scan, .control, &.{ .completed, .free });
    // All prefix points stay producer-contiguous, including consumed publication
    // between a successful guard claim and release. A closed slot emits only its
    // genuine failed claim. Packetization must preserve this exact point order.
    const prefix_points = try recorded.boundaryPoints(.service_render_consumed_prefix);
    const expected_prefix = [_]semantic.Point{
        .{ .role = .render, .site = .service_slot_guard_render_claim, .edge = .before, .index = 0 },
        .{ .role = .render, .site = .service_slot_guard_render_claim, .edge = .after, .index = 0, .value = 0 },
        .{ .role = .render, .site = .service_render_consumed, .edge = .before, .index = 0, .generation = 1, .value = 1 },
        .{ .role = .render, .site = .service_render_consumed, .edge = .after, .index = 0, .generation = 1, .value = 1 },
        .{ .role = .render, .site = .service_slot_guard_render_release, .edge = .before, .index = 0, .generation = 1, .value = 0 },
        .{ .role = .render, .site = .service_slot_guard_render_release, .edge = .after, .index = 0, .generation = 1, .value = 0 },
        .{ .role = .render, .site = .service_slot_guard_render_claim, .edge = .before, .index = 1 },
        .{ .role = .render, .site = .service_slot_guard_render_claim, .edge = .after, .index = 1, .value = 2 },
    };
    try t.expectEqualDeep(@as([]const semantic.Point, &expected_prefix), prefix_points);
    var attempts: usize = 0;
    var consumed_prefix: usize = 0;
    var worker_scan: usize = 0;
    var acceptance_scan: usize = 0;
    for (recorded.boundaries[0..recorded.boundary_count]) |boundary| {
        if (boundary.site == .service_acceptance_attempt) attempts += 1;
        if (boundary.site == .service_render_consumed_prefix) consumed_prefix += 1;
        if (boundary.site == .service_worker_scan) {
            try t.expectEqual(semantic.Role.worker, boundary.role);
            try t.expectEqual(@as(u64, profile().job_capacity), boundary.index);
            try t.expectEqual(@as(u64, 0), boundary.generation);
            try t.expect(boundary.value == null);
            try t.expectEqual(if (worker_scan == 0) semantic.Edge.before else semantic.Edge.after, boundary.edge);
            worker_scan += 1;
        }
        if (boundary.site == .service_acceptance_scan) {
            try t.expectEqual(semantic.Role.control, boundary.role);
            try t.expectEqual(@as(u64, profile().job_capacity), boundary.index);
            try t.expectEqual(if (acceptance_scan == 0) semantic.Edge.before else semantic.Edge.after, boundary.edge);
            acceptance_scan += 1;
        }
    }
    try t.expectEqual(@as(usize, 2), attempts);
    try t.expectEqual(@as(usize, 2), consumed_prefix);
    try t.expectEqual(@as(usize, 2), worker_scan);
    try t.expectEqual(@as(usize, 2), acceptance_scan);
    try t.expectEqual(plain.source_reads * 2, recorded.source_count);
    var prepared: usize = 0;
    var decoded: usize = 0;
    var previous_call: u64 = 0;
    for (recorded.sources[0..recorded.source_count]) |source| {
        try t.expectEqual(@as(u64, 11), source.asset);
        try t.expectEqual(@as(u32, 0), source.error_code);
        if (source.edge == .before) {
            try t.expectEqual(previous_call + 1, source.call);
            previous_call = source.call;
        } else {
            try t.expectEqual(previous_call, source.call);
            try t.expect(!std.mem.allEqual(u8, &source.bytes_hash, 0));
            switch (source.phase) {
                .prepare => {
                    prepared += 1;
                    try t.expect(source.job == 0 and source.slot == null);
                },
                .decode => {
                    decoded += 1;
                    try t.expect(source.job == plain.job and source.slot != null and source.generation != 0);
                },
            }
        }
    }
    try t.expect(prepared > 0 and decoded > 0);
}

test "semantic binding rejects competing hooks foreign detach and capture clock injection" {
    const service = try streaming.Service.create(t.allocator, profile());
    defer service.destroy() catch unreachable;
    var probe: Probe = .{};
    const hooks = probe.hooks();
    service.public_causal_worker_sink = hooks.worker_facts;
    try t.expectError(error.InvalidState, service.attachLiveSemanticQuiescent(hooks));
    service.public_causal_worker_sink = null;
    var clock: semantic.OfflineClock = .{};
    try clock.init(&probe, noClock);
    var offline = hooks;
    offline.clock = &clock;
    try t.expectError(error.InvalidState, service.attachLiveSemanticQuiescent(offline));
    try service.attachLiveSemanticQuiescent(hooks);
    try t.expectError(error.InvalidState, service.attachLiveSemanticQuiescent(hooks));
    try service.attachRuntime();
    try t.expectError(error.DrainPending, service.destroy());
    try t.expect(service.live_semantic_hooks != null);
    try service.detachRuntimeQuiescent();
    var foreign: Probe = .{};
    try t.expectError(error.InvalidState, service.detachLiveSemanticQuiescent(foreign.hooks()));
    try t.expect(service.live_semantic_hooks != null);
    try service.detachLiveSemanticQuiescent(hooks);
    try t.expect(service.live_semantic_hooks == null);
}
fn noClock(_: *anyopaque, _: semantic.ClockStage, _: u64) ?semantic.ClockSample {
    return null;
}
const ClockProbe = struct {
    calls: usize = 0,
    abort_during: ?*semantic.OfflineClock = null,
    fn next(raw: *anyopaque, stage: semantic.ClockStage, job: u64) ?semantic.ClockSample {
        const self: *ClockProbe = @ptrCast(@alignCast(raw));
        self.calls += 1;
        if (self.abort_during) |clock| {
            clock.abort();
            return .{ .value = 555, .available = true };
        }
        if (stage != .begin or job != 1) return null;
        return .{ .value = 0, .available = false };
    }
};
test "offline clock failure is sticky and real decoder cleanup uses native samples" {
    const plain = try exercise(null, null);
    var clock_probe: ClockProbe = .{};
    var clock: semantic.OfflineClock = .{};
    try clock.init(&clock_probe, ClockProbe.next);
    var probe: Probe = .{};
    try t.expectEqualDeep(plain, try exercise(&probe, &clock));
    try t.expect(clock.failed.load(.acquire));
    try t.expectEqual(@as(usize, 2), clock_probe.calls);
    try t.expect(clock.sample(.begin, 99) == null);
    try t.expectEqual(@as(usize, 2), clock_probe.calls);
    var samples: usize = 0;
    for (probe.facts[0..probe.fact_count]) |fact| if (fact == .clock) {
        samples += 1;
        try t.expect(fact.clock.value == 0 and !fact.clock.available and fact.clock.error_code == 0);
    };
    try t.expectEqual(@as(usize, 2), samples);
}
test "abort during clock callback discards returned expected input and blocks later reads" {
    var clock: semantic.OfflineClock = .{};
    var probe: ClockProbe = .{ .abort_during = &clock };
    try clock.init(&probe, ClockProbe.next);
    try t.expect(clock.sample(.begin, 1) == null);
    try t.expect(clock.sample(.end, 1) == null);
    try t.expectEqual(@as(usize, 1), probe.calls);
    try t.expectError(error.InvalidState, clock.validateInitial());
    try t.expect(!semantic.allowedPoint(.{ .role = .render, .site = .ring_consumed, .edge = .after }));
    try t.expect(!semantic.allowedSite(.consumed_release));
}

test "successful native final free releases semantic borrow without synthetic detach authority" {
    const service = try streaming.Service.create(t.allocator, profile());
    var probe: Probe = .{};
    try service.attachLiveSemanticQuiescent(probe.hooks());
    // This thread owns the complete unused lifetime. The binding is not a gate
    // or a source of custody; genuine native destroy owns the final release.
    try service.destroy();
}

test "empty Worker scan retains actual read points within one finite envelope" {
    const service = try streaming.Service.create(t.allocator, profile());
    defer service.destroy() catch unreachable;
    var probe: Probe = .{};
    try service.attachLiveSemanticQuiescent(probe.hooks());
    try t.expect((try service.workerOne()) == null);
    var scans: usize = 0;
    for (probe.boundaries[0..probe.boundary_count]) |boundary| {
        if (boundary.site == .service_worker_scan) {
            try t.expectEqual(if (scans == 0) semantic.Edge.before else semantic.Edge.after, boundary.edge);
            scans += 1;
        }
        try t.expect(boundary.site != .service_worker_selected);
    }
    try t.expectEqual(@as(usize, 2), scans);
    try probe.expectScan(.service_worker_scan, .service_worker_scan, .worker, &.{ .free, .free });
    // Output-only scan facts still carry actual states for legacy/diagnostic
    // observers. The semantic recorder may drop them; they never select work.
    var read_slots: usize = 0;
    for (probe.facts[0..probe.fact_count]) |fact| if (fact == .scan) {
        try t.expectEqual(stream.observation.JobState.free, fact.scan.state);
        read_slots += 1;
    };
    try t.expectEqual(@as(usize, profile().job_capacity), read_slots);
}

const RunningGate = struct {
    entered: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
    saw_readiness_scalar: std.atomic.Value(bool) = .init(false),
    fn point(raw: *anyopaque, value: semantic.Point) void {
        const self: *RunningGate = @ptrCast(@alignCast(raw));
        if (value.site == .service_readiness_job) self.saw_readiness_scalar.store(true, .release);
        if (value.site != .service_worker_running or value.edge != .after) return;
        self.entered.store(true, .release);
        // This sink is attached only via the explicit offline API. It parks
        // the real Worker on its own thread; Control computes original reads.
        while (!self.release.load(.acquire)) std.Thread.yield() catch {};
    }
    fn boundary(_: *anyopaque, _: semantic.BoundaryPoint) void {}
    fn clock(_: *anyopaque, _: semantic.ClockStage, _: u64) ?semantic.ClockSample {
        return .{ .value = 0, .available = false };
    }
    fn wait(self: *RunningGate) !void {
        for (0..1_000_000) |_| {
            if (self.entered.load(.acquire)) return;
            std.Thread.yield() catch {};
        }
        return error.HookDeadline;
    }
};
const NativeWorker = struct {
    service: *streaming.Service,
    result: stream.Error!?u64 = null,
    fn run(self: *NativeWorker) void {
        self.result = self.service.workerOne();
    }
};
test "readiness recomputes identical backlog across actual queued running completed states" {
    var memory: Memory = .{};
    var index = try indexer.build(t.allocator, memory.bytes, .{ .interval_frames = 4800, .target_chunk_bytes = 1024, .max_chunk_bytes = 65536 });
    defer index.deinit();
    const service = try streaming.Service.create(t.allocator, profile());
    defer service.destroy() catch unreachable;
    service.clock = null;
    var gate: RunningGate = .{};
    var clock: semantic.OfflineClock = .{};
    try clock.init(&gate, RunningGate.clock);
    const hooks: stream.LiveSemanticHooks = .{ .cuts = .{ .context = &gate, .point = RunningGate.point, .boundary = RunningGate.boundary }, .clock = &clock };
    try service.attachLiveSemanticReplayQuiescent(hooks);
    defer service.detachLiveSemanticQuiescent(hooks) catch unreachable;
    var asset = try service.prepareAsset(.{
        .sound_index = 0,
        .sound = .{ .key = .{ .id = 11 }, .storage = .streaming, .layout = index.info.layout, .channels = index.info.channels, .channel_mask = index.info.channel_mask, .frames = index.info.audible_frames, .blob_length = memory.bytes.len, .audio_hash = index.encoded_hash, .chunks = .{ .count = @intCast(index.chunks.len) }, .seeks = .{ .count = @intCast(index.seeks.len) } },
        .codec = index.info.codec(@splat(1)),
        .chunks = index.chunks,
        .seeks = index.seeks,
        .source = .{ .context = &memory, .length = memory.bytes.len, .read_at = Memory.read },
    });
    defer {
        asset.retire();
        std.debug.assert(asset.canDestroy());
    }
    const target = try service.open(&asset, .{ .generation = 1, .transport_epoch = 1, .group = 21, .layer = 31 });
    defer service.close(target) catch unreachable;
    const other = try service.open(&asset, .{ .generation = 1, .transport_epoch = 1, .group = 21, .layer = 32 });
    const position: @import("sme-trace").schema.Position = .{ .accepted_control_frame = 0, .control_tick = 1, .input_order = 0 };
    defer {
        service.cancel(other) catch unreachable;
        _ = service.acceptCompleted(position) catch unreachable;
        service.close(other) catch unreachable;
    }
    const job = (try service.request(other)).?;
    var queued_observed: stream.readiness_observation.QueryRead = .{};
    const queued = try service.readinessObserved(target, position, 1, 1, &queued_observed, .{}, null);
    try t.expectEqual(stream.observation.JobState.queued, queued_observed.state(0));
    try t.expectEqual(@as(u32, 1), queued.payload.readiness_snapshot.facts.backlog_jobs);
    try t.expectEqual(@as(u64, profile().decode_chunk_frames), queued.payload.readiness_snapshot.facts.backlog_frames);
    var worker: NativeWorker = .{ .service = service };
    {
        const thread = try std.Thread.spawn(.{}, NativeWorker.run, .{&worker});
        defer {
            gate.release.store(true, .release);
            thread.join();
        }
        try gate.wait();
        var running_observed: stream.readiness_observation.QueryRead = .{};
        const running = try service.readinessObserved(target, position, 1, 1, &running_observed, .{}, null);
        try t.expectEqual(stream.observation.JobState.running, running_observed.state(0));
        try t.expectEqualDeep(queued, running);
    }
    try t.expectEqual(job, (try worker.result).?);
    var completed_observed: stream.readiness_observation.QueryRead = .{};
    const completed = try service.readinessObserved(target, position, 1, 1, &completed_observed, .{}, null);
    try t.expectEqual(stream.observation.JobState.completed, completed_observed.state(0));
    try t.expectEqualDeep(queued, completed);
    try t.expect(!gate.saw_readiness_scalar.load(.acquire));
    const accepted = (try service.acceptCompleted(position)).?;
    try t.expectEqual(job, accepted.input.payload.worker.job);
}

test "offline semantic consume checkpoints bracket actual release and capture cannot install them" {
    const plain = try exercise(null, null);
    var probe: Probe = .{ .enable_consume = true };
    const service = try streaming.Service.create(t.allocator, profile());
    defer service.destroy() catch unreachable;
    try t.expectError(error.InvalidState, service.attachLiveSemanticQuiescent(probe.hooks()));
    try t.expect(service.live_semantic_hooks == null);
    const RawClock = struct {
        fn next(_: *anyopaque, _: semantic.ClockStage, _: u64) ?semantic.ClockSample {
            return .{ .value = 0, .available = false };
        }
    };
    var clock: semantic.OfflineClock = .{};
    try clock.init(&probe, RawClock.next);
    try t.expectEqualDeep(plain, try exercise(&probe, &clock));
    try t.expect(!probe.lost and !clock.failed.load(.acquire));
    try t.expectEqual(@as(usize, 2), probe.consume_count);
    try t.expectEqual(@as(u64, 0), probe.consume_values[0]);
    try t.expectEqual(@as(u64, 1), probe.consume_values[1]);
    for (probe.consume_points, 0..) |point, i| {
        try t.expectEqual(@as(u64, 0), point.index);
        try t.expectEqual(@as(u64, 1), point.generation);
        try t.expectEqual(@as(u64, 1), point.value);
        try t.expect(point.site == .stream_consumed_release);
        try t.expect(point.edge == (if (i == 0) @as(@TypeOf(point.edge), .before) else .after));
    }
}

const ForeignVisibilityObserver = struct {
    calls: usize = 0,
    last: streaming.stream.render_observation.Attempt = .{},
    fn call(raw: *anyopaque, actual: *const streaming.stream.render_observation.Attempt) void {
        const self: *ForeignVisibilityObserver = @ptrCast(@alignCast(raw));
        self.calls += 1;
        self.last = actual.*;
    }
};
test "visibility attempt observer is rejected by strict semantic attachment without mutation" {
    const service = try streaming.Service.create(t.allocator, profile());
    defer service.destroy() catch unreachable;
    var probe: Probe = .{};
    var foreign: ForeignVisibilityObserver = .{};
    service.test_visibility_attempt = .{ .context = &foreign, .call = ForeignVisibilityObserver.call };
    defer service.test_visibility_attempt = null;
    try t.expectError(error.InvalidState, service.attachLiveSemanticQuiescent(probe.hooks()));
    try t.expect(service.live_semantic_hooks == null);
    try t.expectEqual(@as(usize, 0), foreign.calls);
    service.test_visibility_attempt = null;
    try service.attachLiveSemanticQuiescent(probe.hooks());
    try service.detachLiveSemanticQuiescent(probe.hooks());
}

test "visibility attempt observer copies reached empty and error facts after original errdefer" {
    const service = try streaming.Service.create(t.allocator, profile());
    defer service.destroy() catch unreachable;
    var probe: ForeignVisibilityObserver = .{};
    service.test_visibility_attempt = .{ .context = &probe, .call = ForeignVisibilityObserver.call };
    defer service.test_visibility_attempt = null;
    try t.expect((try service.admitPublication(0, 7, 64, 0)) == null);
    try t.expectEqual(@as(usize, 1), probe.calls);
    try t.expect(probe.last.result == .empty and probe.last.descriptor == null);
    try t.expectEqual(@as(u64, 7), probe.last.gate);
    var actual: streaming.stream.render_observation.Attempt = .{};
    try t.expectError(error.InvalidState, service.admitPublicationObserved(1, 8, 128, 0, &actual));
    try t.expectEqualDeep(actual, probe.last);
    try t.expectEqual(@as(usize, 2), probe.calls);
    try t.expect(probe.last.result == .failed and probe.last.error_code == @intFromError(error.InvalidState));
    try t.expect(!probe.last.effects.visible_advanced and !probe.last.effects.read_advanced);
    service.test_visibility_attempt = null;
    try t.expectError(error.InvalidState, service.admitPublication(1, 8, 128, 0));
    try t.expectEqual(@as(usize, 2), probe.calls);
}

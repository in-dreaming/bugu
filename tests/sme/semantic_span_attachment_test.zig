//! Narrow attachment test. One thread owns Service, all lanes and every
//! call. No synthetic occupied slots, fabricated PCM, fake joins or stale reads.
//! Run with the existing SME module/native-Opus test imports after integration.
const std = @import("std");
const t = std.testing;
const streaming = @import("sme-streaming");
const stream = streaming.stream;
const order = @import("sme-capture-order");
const opus = @import("sme-opus");
const indexer = @import("sme-stream-index");
const fixtures = @import("sme-opus-fixtures");

fn profile() streaming.StreamCapacityProfile {
    return .{ .max_streams = 2, .job_capacity = 2, .completion_capacity = 2, .visibility_capacity = 2, .ring_frames = 1024, .decode_chunk_frames = 128, .critical_frames = 64, .low_frames = 256, .high_frames = 768, .max_encoded_chunk_bytes = 65536 };
}
const Memory = struct {
    bytes: []const u8 = fixtures.cases[0].encoded,
    fn read(raw: *anyopaque, offset: u64, destination: []u8) opus.Error!void {
        const self: *Memory = @ptrCast(@alignCast(raw));
        if (offset > self.bytes.len or destination.len > self.bytes.len - offset) return error.TruncatedContainer;
        @memcpy(destination, self.bytes[@intCast(offset)..][0..destination.len]);
    }
};
const Fixture = struct {
    index: indexer.Index = undefined,
    memory: Memory = .{},
    service: *streaming.Service = undefined,
    asset: streaming.Asset = undefined,
    fn initInPlace(self: *Fixture) !void {
        self.index = try indexer.build(t.allocator, self.memory.bytes, .{ .interval_frames = 4800, .target_chunk_bytes = 1024, .max_chunk_bytes = 65536 });
        errdefer self.index.deinit();
        self.service = try streaming.Service.create(t.allocator, profile());
        errdefer self.service.destroy() catch unreachable;
        self.asset = try self.service.prepareAsset(.{
            .sound_index = 0,
            .sound = .{ .key = .{ .id = 11 }, .storage = .streaming, .layout = self.index.info.layout, .channels = self.index.info.channels, .channel_mask = self.index.info.channel_mask, .frames = self.index.info.audible_frames, .blob_length = self.memory.bytes.len, .audio_hash = self.index.encoded_hash, .chunks = .{ .count = @intCast(self.index.chunks.len) }, .seeks = .{ .count = @intCast(self.index.seeks.len) } },
            .codec = self.index.info.codec(@splat(1)),
            .chunks = self.index.chunks,
            .seeks = self.index.seeks,
            .source = .{ .context = &self.memory, .length = self.memory.bytes.len, .read_at = Memory.read },
        });
    }
    fn open(self: *Fixture, layer: u64) !streaming.Handle {
        return self.service.open(&self.asset, .{ .generation = 1, .transport_epoch = 1, .group = 21, .layer = layer });
    }
    fn deinit(self: *Fixture) void {
        self.service.destroy() catch unreachable;
        self.asset.retire();
        std.debug.assert(self.asset.canDestroy());
        self.index.deinit();
    }
};
const Lanes = struct {
    control: order.Storage(256) = .{},
    render: order.Storage(256) = .{},
    worker: order.Storage(256) = .{},
    fn initInPlace(self: *Lanes) !void {
        try self.control.initInPlace(.control);
        try self.render.initInPlace(.render);
        try self.worker.initInPlace(.worker);
    }
    fn roles(self: *Lanes) order.Roles {
        return .{ .control = &self.control.collector, .render = &self.render.collector, .worker = &self.worker.collector };
    }
};
const Probe = struct {
    consumed: u32 = 0,
    consumed_points: u32 = 0,
    finite_points: u32 = 0,
    span_points: u32 = 0,
    clock_calls: u32 = 0,
    observed_ring: ?*streaming.Ring = null,
    release_before: ?stream.OfflineCheckpoint = null,
    release_after: ?stream.OfflineCheckpoint = null,
    consumed_before: ?u64 = null,
    consumed_after: ?u64 = null,
    fn hooks(self: *Probe) stream.OfflineReplayHooks {
        return .{ .context = self, .checkpoint = checkpoint, .clock = clock };
    }
    fn emit(raw: *anyopaque, _: stream.Consumed) void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        self.consumed += 1;
    }
    fn checkpoint(raw: *anyopaque, point: stream.OfflineCheckpoint) void {
        const self: *Probe = @ptrCast(@alignCast(raw));
        if (point.site == .stream_consumed_release) {
            self.consumed_points += 1;
            if (point.edge == .before) {
                self.release_before = point;
                if (self.observed_ring) |pcm| self.consumed_before = pcm.consumed.load(.acquire);
            } else {
                self.release_after = point;
                if (self.observed_ring) |pcm| self.consumed_after = pcm.consumed.load(.acquire);
            }
        } else {
            self.finite_points += 1;
        }
        if (point.site == .render_consumed) self.span_points += 1;
    }
    fn ringCheckpoint(_: *anyopaque, _: stream.ConsumedCheckpoint) void {}
    fn clock(raw: *anyopaque, _: stream.WorkerClockStage, _: u64) stream.OfflineClockSample {
        const self: *Probe = @ptrCast(@alignCast(raw));
        self.clock_calls += 1;
        return .{ .value = 0, .available = false };
    }
    fn foreignCheckpoint(_: *anyopaque, _: stream.OfflineCheckpoint) void {}
    fn foreignClock(_: *anyopaque, _: stream.WorkerClockStage, _: u64) stream.OfflineClockSample {
        return .{ .value = 1, .available = true };
    }
};
const Seen = struct {
    consumed: u32 = 0,
    produced: u32 = 0,
    ring_read: u32 = 0,
    span: u32 = 0,
};
fn drain(lane: *order.RoleCollector) Seen {
    var seen: Seen = .{};
    while (lane.pop()) |point| {
        if (point.site) |site| switch (site) {
            .consumed_release => seen.consumed += 1,
            .produced_release => seen.produced += 1,
            .ring_consumed => seen.ring_read += 1,
            .service_render_consumed => seen.span += 1,
            else => {},
        };
    }
    return seen;
}
fn expectShape(service: *streaming.Service, handle: streaming.Handle, roles: order.Roles, semantic: bool, consumed: bool) !void {
    const source = try service.renderSource(handle);
    const pcm = source.ring;
    try t.expect(pcm.order_control.?.collector == roles.control);
    try t.expectEqual(@as(u64, handle.index), pcm.order_control.?.index);
    try t.expectEqual(handle.generation, pcm.order_control.?.generation);
    if (semantic) {
        try t.expect(pcm.order_render == null);
    } else {
        try t.expect(pcm.order_render.?.collector == roles.render);
        try t.expectEqual(@as(u64, handle.index), pcm.order_render.?.index);
        try t.expectEqual(handle.generation, pcm.order_render.?.generation);
    }
    try t.expectEqual(consumed, pcm.consume_observer != null);
}

fn exercise(semantic: bool, offline: bool, fail_observer: bool) !void {
    return exerciseMode(if (semantic) .semantic_span else .prerequisite, offline, fail_observer);
}
fn exerciseMode(mode: stream.OrderAttachmentMode, offline: bool, fail_observer: bool) !void {
    const semantic = mode != .prerequisite;
    const consumed_callbacks = mode != .semantic_span;
    if (!order.supported_target) return error.SkipZigTest;
    var f: Fixture = .{};
    try f.initInPlace();
    defer f.deinit();
    const service = f.service;
    var lanes: Lanes = .{};
    try lanes.initInPlace();
    var probe: Probe = .{};
    const hooks = probe.hooks();
    if (offline) service.offline_causal_replay = hooks;
    if (!semantic and !offline) service.public_causal_consumed_sink = .{ .context = &probe, .emit = Probe.emit };
    try service.attachRuntime();
    switch (mode) {
        .prerequisite => try service.attachOrderPrerequisiteQuiescent(lanes.roles()),
        .semantic_span => try service.attachOrderSemanticSpanQuiescent(lanes.roles()),
        .semantic_replay => try service.attachOrderSemanticReplayQuiescent(lanes.roles(), hooks),
    }
    if (fail_observer) {
        lanes.control.collector.invalidateSource();
        lanes.render.collector.invalidateSource();
        lanes.worker.collector.invalidateSource();
    }
    const handle = try f.open(31);
    try expectShape(service, handle, lanes.roles(), semantic, consumed_callbacks);
    try t.expect(!service.replay_mode);
    lanes.control.collector.begin(1);
    const job = (try service.request(handle)).?;
    lanes.control.collector.end(0);
    _ = drain(&lanes.control.collector);
    lanes.worker.collector.begin(1);
    try t.expectEqual(job, (try service.workerOne()).?);
    lanes.worker.collector.end(0);
    _ = drain(&lanes.worker.collector);
    lanes.control.collector.begin(2);
    const accepted = (try service.acceptCompletedWithBatch(.{ .accepted_control_frame = 0, .control_tick = 1, .input_order = 0 }, 1)).?;
    lanes.control.collector.end(0);
    try t.expectEqual(job, accepted.input.payload.worker.job);
    try t.expectEqual(@as(u64, 1), service.accepted_count);
    const control = drain(&lanes.control.collector);
    if (!fail_observer) {
        try t.expectEqual(@as(u32, 2), control.produced);
        try t.expect(control.ring_read >= 2);
    }
    const source = try service.renderSource(handle);
    const pcm = source.ring;
    probe.observed_ring = pcm;
    try t.expect(pcm.gated);
    try t.expect(pcm.produced.load(.acquire) > 0);
    try t.expectEqual(@as(u64, 0), pcm.visible_produced.load(.acquire));
    lanes.render.collector.begin(1);
    service.beginRenderGate(1, 0);
    const frontier = service.publicationFrontier();
    try t.expect((try service.admitPublication(frontier, 1, 0, 0)) != null);
    lanes.render.collector.end(0);
    _ = drain(&lanes.render.collector);
    lanes.render.collector.begin(2);
    var sample: [1]f32 = undefined;
    try t.expect(pcm.peek(0, 0, &sample));
    pcm.consume();
    lanes.render.collector.end(0);
    const consumed = drain(&lanes.render.collector);
    try t.expectEqual(@as(u32, if (semantic or fail_observer) 0 else 2), consumed.consumed);
    try t.expectEqual(@as(u64, 1), pcm.consumed.load(.acquire));
    try t.expectEqual(@as(u64, 0), pcm.control_consumed.load(.acquire));
    lanes.render.collector.begin(3);
    service.endRenderSpan(1);
    lanes.render.collector.end(0);
    const span = drain(&lanes.render.collector);
    if (!fail_observer) try t.expectEqual(@as(u32, 2), span.span);
    try t.expectEqual(@as(u64, 1), pcm.control_consumed.load(.acquire));
    try t.expectEqual(@as(u64, 1), service.observation_frame.load(.acquire));
    try t.expectEqual(@as(u32, if (!semantic and !offline) 1 else 0), probe.consumed);
    try t.expectEqual(@as(u32, if (consumed_callbacks and offline) 2 else 0), probe.consumed_points);
    if (consumed_callbacks and offline) {
        const before = probe.release_before.?;
        const after = probe.release_after.?;
        try t.expectEqual(@as(u64, handle.index), before.index);
        try t.expectEqual(handle.generation, before.generation);
        try t.expectEqual(@as(u64, 1), before.value);
        try t.expectEqual(before.index, after.index);
        try t.expectEqual(before.generation, after.generation);
        try t.expectEqual(before.value, after.value);
        // The existing callback surrounds the actual atomic release. It does
        // not inject a cursor or infer successful consumption from a span end.
        try t.expectEqual(@as(?u64, 0), probe.consumed_before);
        try t.expectEqual(@as(?u64, 1), probe.consumed_after);
    } else {
        try t.expect(probe.release_before == null and probe.release_after == null);
    }
    if (offline) {
        try t.expect(probe.finite_points > 0);
        try t.expectEqual(@as(u32, 2), probe.clock_calls);
        try t.expectEqual(@as(u32, 2), probe.span_points);
    }
    lanes.control.collector.begin(3);
    try t.expect(service.pollVisibility() != null);
    lanes.control.collector.end(0);
    _ = drain(&lanes.control.collector);
    try t.expectEqual(service.publication_head.load(.acquire), service.publication_tail.load(.acquire));
    lanes.control.collector.begin(4);
    try service.close(handle);
    lanes.control.collector.end(0);
    _ = drain(&lanes.control.collector);
    try t.expect(pcm.stopped.load(.acquire));
    try t.expect(pcm.order_control == null and pcm.order_render == null and pcm.consume_observer == null);
    try t.expectEqual(fail_observer, lanes.control.collector.incomplete());
    try t.expectEqual(fail_observer, lanes.render.collector.incomplete());
    try t.expectEqual(fail_observer, lanes.worker.collector.incomplete());
    switch (mode) {
        .prerequisite => try service.detachOrderPrerequisiteQuiescent(),
        .semantic_span => try service.detachOrderSemanticSpanQuiescent(lanes.roles()),
        .semantic_replay => try service.detachOrderSemanticReplayQuiescent(lanes.roles(), hooks),
    }
    if (offline) try t.expect(std.meta.eql(hooks, service.offline_causal_replay.?));
    try t.expectEqual(stream.OrderAttachmentMode.prerequisite, service.prerequisite_order_mode);
    try service.detachRuntimeQuiescent();
    service.detachConsumedObserverQuiescent();
    service.offline_causal_replay = null;
}

test "legacy exact attachment retains paired Ring lanes and consumed capture or offline callbacks" {
    try exercise(false, false, false);
    try exercise(false, true, false);
}
test "semantic attachment starts Control-only in capture and offline modes and retains finite span effects" {
    try exercise(true, false, false);
    try exercise(true, true, false);
}
test "sticky observer failure cannot suppress actual decode publication admission consume span or close" {
    try exercise(true, false, true);
    try exercise(true, true, true);
}

test "semantic attachment rejects consumed sink and invalid collector identities without mutation" {
    if (!order.supported_target) return error.SkipZigTest;
    var f: Fixture = .{};
    try f.initInPlace();
    defer f.deinit();
    const service = f.service;
    var lanes: Lanes = .{};
    try lanes.initInPlace();
    var probe: Probe = .{};
    service.public_causal_consumed_sink = .{ .context = &probe, .emit = Probe.emit };
    try t.expectError(error.InvalidState, service.attachOrderSemanticSpanQuiescent(lanes.roles()));
    try t.expect(service.prerequisite_order == null);
    try t.expectEqual(stream.OrderAttachmentMode.prerequisite, service.prerequisite_order_mode);
    try t.expect(service.public_causal_consumed_sink.?.context == @as(*anyopaque, @ptrCast(&probe)));
    service.public_causal_consumed_sink = null;
    var bad = lanes.roles();
    bad.render = bad.control;
    try t.expectError(error.InvalidState, service.attachOrderSemanticSpanQuiescent(bad));
    var copied = lanes.control;
    bad = lanes.roles();
    bad.control = &copied.collector;
    try t.expectError(error.InvalidState, service.attachOrderSemanticSpanQuiescent(bad));
    bad = lanes.roles();
    bad.control = &lanes.render.collector;
    bad.render = &lanes.control.collector;
    try t.expectError(error.InvalidState, service.attachOrderSemanticSpanQuiescent(bad));
    try service.attachOrderSemanticSpanQuiescent(lanes.roles());
    try t.expectError(error.InvalidState, service.attachOrderPrerequisiteQuiescent(lanes.roles()));
    // Invalid direct configuration is diagnosed before stream/asset mutation.
    service.public_causal_consumed_sink = .{ .context = &probe, .emit = Probe.emit };
    const references = f.asset.references.load(.acquire);
    const free_count = service.free_stream_count;
    try t.expectError(error.InvalidState, f.open(31));
    try t.expectEqual(references, f.asset.references.load(.acquire));
    try t.expectEqual(free_count, service.free_stream_count);
    try t.expectEqual(@as(u64, 1), service.next_generation);
    try t.expectError(error.InvalidState, service.detachOrderSemanticSpanQuiescent(lanes.roles()));
    try t.expectEqual(stream.OrderAttachmentMode.semantic_span, service.prerequisite_order_mode);
    service.public_causal_consumed_sink = null;
    try service.detachOrderSemanticSpanQuiescent(lanes.roles());
    lanes.control.collector.begin(1);
    lanes.control.collector.end(0);
    _ = drain(&lanes.control.collector);
    try t.expectError(error.InvalidState, service.attachOrderSemanticSpanQuiescent(lanes.roles()));
    try t.expectEqual(stream.OrderAttachmentMode.prerequisite, service.prerequisite_order_mode);
}

test "semantic detach rejects wrong roles mixed bindings and foreign observers atomically" {
    if (!order.supported_target) return error.SkipZigTest;
    var f: Fixture = .{};
    try f.initInPlace();
    defer f.deinit();
    const service = f.service;
    var lanes: Lanes = .{};
    try lanes.initInPlace();
    var other: Lanes = .{};
    try other.initInPlace();
    try service.attachOrderSemanticSpanQuiescent(lanes.roles());
    const first = try f.open(31);
    const second = try f.open(32);
    const a = try service.ringFor(first);
    const b = try service.ringFor(second);
    const saved = b.order_control;
    try t.expectError(error.InvalidState, service.detachOrderSemanticSpanQuiescent(other.roles()));
    try t.expectError(error.InvalidState, service.detachOrderPrerequisiteQuiescent());
    try expectShape(service, first, lanes.roles(), true, false);
    try expectShape(service, second, lanes.roles(), true, false);
    // A later bad slot must not clear an earlier good slot.
    b.order_control.?.collector = &other.control.collector;
    try t.expectError(error.InvalidState, service.detachOrderSemanticSpanQuiescent(lanes.roles()));
    try t.expect(a.order_control.?.collector == &lanes.control.collector);
    try t.expect(b.order_control.?.collector == &other.control.collector);
    b.order_control = saved;
    b.order_control.?.generation += 1;
    try t.expectError(error.InvalidState, service.detachOrderSemanticSpanQuiescent(lanes.roles()));
    try t.expect(a.order_control != null and b.order_control.?.generation == second.generation + 1);
    b.order_control = saved;
    b.order_control.?.index = first.index;
    try t.expectError(error.InvalidState, service.detachOrderSemanticSpanQuiescent(lanes.roles()));
    try t.expect(a.order_control != null and b.order_control.?.index == first.index);
    b.order_control = saved;
    b.order_render = .{ .collector = &lanes.render.collector, .index = second.index, .generation = second.generation };
    try t.expectError(error.InvalidState, service.detachOrderSemanticSpanQuiescent(lanes.roles()));
    try t.expect(a.order_control != null and b.order_render != null);
    b.order_render = null;
    var probe: Probe = .{};
    b.consume_observer = .{ .context = &probe, .index = second.index, .generation = second.generation, .emit = Probe.emit, .checkpoint = Probe.ringCheckpoint };
    try t.expectError(error.InvalidState, service.detachOrderSemanticSpanQuiescent(lanes.roles()));
    try t.expect(a.order_control != null and b.consume_observer.?.context == @as(*anyopaque, @ptrCast(&probe)));
    try t.expectEqual(stream.OrderAttachmentMode.semantic_span, service.prerequisite_order_mode);
    b.consume_observer = null;
    // Test-only restoration above is exclusively corruption-test cleanup.
    // Production attachment never installs and clears a Render binding.
    try service.detachOrderSemanticSpanQuiescent(lanes.roles());
    try t.expect(a.order_control == null and b.order_control == null);
    try t.expect(service.prerequisite_order == null);
    try t.expectEqual(stream.OrderAttachmentMode.prerequisite, service.prerequisite_order_mode);
    try service.close(first);
    try service.close(second);
    // A closed lifetime is not fresh, even with new pristine lanes.
    try t.expectError(error.InvalidState, service.attachOrderSemanticSpanQuiescent(other.roles()));
    try t.expectError(error.InvalidState, service.detachOrderSemanticSpanQuiescent(lanes.roles()));
}

test "default service has no added observer and exact detach preserves both lanes on mismatch" {
    if (!order.supported_target) return error.SkipZigTest;
    var f: Fixture = .{};
    try f.initInPlace();
    defer f.deinit();
    const service = f.service;
    try t.expectEqual(stream.OrderAttachmentMode.prerequisite, service.prerequisite_order_mode);
    const ordinary = try f.open(31);
    const pcm = try service.ringFor(ordinary);
    try t.expect(pcm.order_control == null and pcm.order_render == null and pcm.consume_observer == null);
    try t.expect(!service.replay_mode);
    try service.close(ordinary);

    var exact: Fixture = .{};
    try exact.initInPlace();
    defer exact.deinit();
    var lanes: Lanes = .{};
    try lanes.initInPlace();
    var other: Lanes = .{};
    try other.initInPlace();
    try exact.service.attachOrderPrerequisiteQuiescent(lanes.roles());
    const first = try exact.open(31);
    const second = try exact.open(32);
    const a = try exact.service.ringFor(first);
    const b = try exact.service.ringFor(second);
    const saved = b.order_render;
    try t.expectError(error.InvalidState, exact.service.detachOrderSemanticSpanQuiescent(lanes.roles()));
    b.order_render.?.collector = &other.render.collector;
    try t.expectError(error.InvalidState, exact.service.detachOrderPrerequisiteQuiescent());
    try t.expect(a.order_control != null and a.order_render != null);
    try t.expect(b.order_control != null and b.order_render.?.collector == &other.render.collector);
    b.order_render = saved;
    try exact.service.detachOrderPrerequisiteQuiescent();
    try t.expect(a.order_control == null and a.order_render == null);
    try t.expect(b.order_control == null and b.order_render == null);
    try exact.service.close(first);
    try exact.service.close(second);
}

test "fresh semantic offline attachment paces actual consumption without capture per-sample events" {
    try exerciseMode(.semantic_replay, true, false);
    // Failed observation lanes must not gate the real engine or offline pacing.
    try exerciseMode(.semantic_replay, true, true);
}

fn expectRejectedReplayAttach(f: *Fixture, roles: order.Roles, hooks: stream.OfflineReplayHooks) !void {
    const service = f.service;
    const previous_roles = service.prerequisite_order;
    const previous_mode = service.prerequisite_order_mode;
    const previous_hooks = service.offline_causal_replay;
    const references = f.asset.references.load(.acquire);
    const free_count = service.free_stream_count;
    const generation = service.next_generation;
    try t.expectError(error.InvalidState, service.attachOrderSemanticReplayQuiescent(roles, hooks));
    try t.expect(std.meta.eql(previous_roles, service.prerequisite_order));
    try t.expectEqual(previous_mode, service.prerequisite_order_mode);
    try t.expect(std.meta.eql(previous_hooks, service.offline_causal_replay));
    try t.expectEqual(references, f.asset.references.load(.acquire));
    try t.expectEqual(free_count, service.free_stream_count);
    try t.expectEqual(generation, service.next_generation);
}

fn expectRejectedReplayOpen(f: *Fixture) !void {
    const service = f.service;
    const roles = service.prerequisite_order;
    const references = f.asset.references.load(.acquire);
    const free_count = service.free_stream_count;
    const generation = service.next_generation;
    try t.expectError(error.InvalidState, f.open(31));
    try t.expect(std.meta.eql(roles, service.prerequisite_order));
    try t.expectEqual(stream.OrderAttachmentMode.semantic_replay, service.prerequisite_order_mode);
    try t.expectEqual(references, f.asset.references.load(.acquire));
    try t.expectEqual(free_count, service.free_stream_count);
    try t.expectEqual(generation, service.next_generation);
}

test "semantic offline attachment requires exact installed hooks pristine roles and non-injecting fresh service" {
    if (!order.supported_target) return error.SkipZigTest;
    var f: Fixture = .{};
    try f.initInPlace();
    defer f.deinit();
    const service = f.service;
    var lanes: Lanes = .{};
    try lanes.initInPlace();
    var other: Lanes = .{};
    try other.initInPlace();
    var probe: Probe = .{};
    var foreign: Probe = .{};
    const hooks = probe.hooks();
    try expectRejectedReplayAttach(&f, lanes.roles(), hooks);
    service.offline_causal_replay = hooks;
    var wrong = hooks;
    wrong.context = &foreign;
    try expectRejectedReplayAttach(&f, lanes.roles(), wrong);
    wrong = hooks;
    wrong.checkpoint = Probe.foreignCheckpoint;
    try expectRejectedReplayAttach(&f, lanes.roles(), wrong);
    wrong = hooks;
    wrong.clock = Probe.foreignClock;
    try expectRejectedReplayAttach(&f, lanes.roles(), wrong);
    service.replay_mode = true;
    try expectRejectedReplayAttach(&f, lanes.roles(), hooks);
    try t.expect(service.replay_mode);
    service.replay_mode = false;
    service.public_causal_consumed_sink = .{ .context = &probe, .emit = Probe.emit };
    try expectRejectedReplayAttach(&f, lanes.roles(), hooks);
    try t.expect(service.public_causal_consumed_sink != null);
    service.public_causal_consumed_sink = null;

    var bad = lanes.roles();
    bad.render = bad.control;
    try expectRejectedReplayAttach(&f, bad, hooks);
    var copied = lanes.worker;
    bad = lanes.roles();
    bad.worker = &copied.collector;
    try expectRejectedReplayAttach(&f, bad, hooks);
    bad = lanes.roles();
    bad.render = &lanes.worker.collector;
    bad.worker = &lanes.render.collector;
    try expectRejectedReplayAttach(&f, bad, hooks);
    other.render.collector.begin(1);
    other.render.collector.end(0);
    _ = drain(&other.render.collector);
    try expectRejectedReplayAttach(&f, other.roles(), hooks);
    var failed: Lanes = .{};
    try failed.initInPlace();
    failed.control.collector.invalidateSource();
    try expectRejectedReplayAttach(&f, failed.roles(), hooks);

    try service.attachOrderSemanticReplayQuiescent(lanes.roles(), hooks);
    try expectRejectedReplayAttach(&f, lanes.roles(), hooks);
    try t.expectError(error.InvalidState, service.attachOrderSemanticSpanQuiescent(lanes.roles()));
    try t.expectError(error.InvalidState, service.attachOrderPrerequisiteQuiescent(lanes.roles()));
    service.offline_causal_replay = null;
    try expectRejectedReplayOpen(&f);
    service.offline_causal_replay = hooks;
    service.replay_mode = true;
    try expectRejectedReplayOpen(&f);
    service.replay_mode = false;
    service.public_causal_consumed_sink = .{ .context = &probe, .emit = Probe.emit };
    try expectRejectedReplayOpen(&f);
    service.public_causal_consumed_sink = null;
    // Never-opened rings remain undefined; empty detach must not inspect them.
    try service.detachOrderSemanticReplayQuiescent(lanes.roles(), hooks);
    try t.expect(service.prerequisite_order == null);
    try t.expectEqual(stream.OrderAttachmentMode.prerequisite, service.prerequisite_order_mode);
    try t.expect(std.meta.eql(hooks, service.offline_causal_replay.?));
    // Even an unused capture/exact attachment cannot be promoted in place.
    try service.attachOrderSemanticSpanQuiescent(lanes.roles());
    try expectRejectedReplayAttach(&f, lanes.roles(), hooks);
    try service.detachOrderSemanticSpanQuiescent(lanes.roles());
    try service.attachOrderPrerequisiteQuiescent(lanes.roles());
    try expectRejectedReplayAttach(&f, lanes.roles(), hooks);
    try service.detachOrderPrerequisiteQuiescent();
    service.offline_causal_replay = null;
}

test "semantic offline attachment rejects occupied and previously closed owners" {
    if (!order.supported_target) return error.SkipZigTest;
    var f: Fixture = .{};
    try f.initInPlace();
    defer f.deinit();
    var lanes: Lanes = .{};
    try lanes.initInPlace();
    var probe: Probe = .{};
    const handle = try f.open(31);
    const pcm = try f.service.ringFor(handle);
    const hooks = probe.hooks();
    f.service.offline_causal_replay = hooks;
    try expectRejectedReplayAttach(&f, lanes.roles(), hooks);
    try t.expect(pcm.order_control == null and pcm.order_render == null and pcm.consume_observer == null);
    try f.service.close(handle);
    try expectRejectedReplayAttach(&f, lanes.roles(), hooks);
    f.service.offline_causal_replay = null;
}

fn expectRejectedReplayDetach(service: *streaming.Service, roles: order.Roles, hooks: stream.OfflineReplayHooks, a: *streaming.Ring, b: *streaming.Ring) !void {
    const previous_roles = service.prerequisite_order;
    const previous_mode = service.prerequisite_order_mode;
    const previous_hooks = service.offline_causal_replay;
    const previous_replay = service.replay_mode;
    const previous_sink = service.public_causal_consumed_sink;
    const a_control = a.order_control;
    const a_render = a.order_render;
    const a_observer = a.consume_observer;
    const b_control = b.order_control;
    const b_render = b.order_render;
    const b_observer = b.consume_observer;
    try t.expectError(error.InvalidState, service.detachOrderSemanticReplayQuiescent(roles, hooks));
    try t.expect(std.meta.eql(previous_roles, service.prerequisite_order));
    try t.expectEqual(previous_mode, service.prerequisite_order_mode);
    try t.expect(std.meta.eql(previous_hooks, service.offline_causal_replay));
    try t.expectEqual(previous_replay, service.replay_mode);
    try t.expect(std.meta.eql(previous_sink, service.public_causal_consumed_sink));
    try t.expect(std.meta.eql(a_control, a.order_control));
    try t.expect(std.meta.eql(a_render, a.order_render));
    try t.expect(std.meta.eql(a_observer, a.consume_observer));
    try t.expect(std.meta.eql(b_control, b.order_control));
    try t.expect(std.meta.eql(b_render, b.order_render));
    try t.expect(std.meta.eql(b_observer, b.consume_observer));
}

test "semantic offline detach validates every role hook and occupied-ring binding before mutation" {
    if (!order.supported_target) return error.SkipZigTest;
    var f: Fixture = .{};
    try f.initInPlace();
    defer f.deinit();
    const service = f.service;
    var lanes: Lanes = .{};
    try lanes.initInPlace();
    var other: Lanes = .{};
    try other.initInPlace();
    var probe: Probe = .{};
    var foreign: Probe = .{};
    const hooks = probe.hooks();
    service.offline_causal_replay = hooks;
    try service.attachOrderSemanticReplayQuiescent(lanes.roles(), hooks);
    const first = try f.open(31);
    const second = try f.open(32);
    try t.expect(first.index < second.index);
    const a = try service.ringFor(first);
    const b = try service.ringFor(second);
    try expectShape(service, first, lanes.roles(), true, true);
    try expectShape(service, second, lanes.roles(), true, true);
    try t.expectError(error.InvalidState, service.detachOrderPrerequisiteQuiescent());
    try t.expectError(error.InvalidState, service.detachOrderSemanticSpanQuiescent(lanes.roles()));
    try expectShape(service, first, lanes.roles(), true, true);
    try expectShape(service, second, lanes.roles(), true, true);

    inline for (.{ order.Role.control, order.Role.render, order.Role.worker }) |role| {
        var wrong_roles = lanes.roles();
        switch (role) {
            .control => wrong_roles.control = &other.control.collector,
            .render => wrong_roles.render = &other.render.collector,
            .worker => wrong_roles.worker = &other.worker.collector,
        }
        try expectRejectedReplayDetach(service, wrong_roles, hooks, a, b);
        const lane = lanes.roles().get(role);
        lane.address = null;
        try expectRejectedReplayDetach(service, lanes.roles(), hooks, a, b);
        try t.expect(lane.address == null);
        lane.address = lane;
        lane.role = if (role == .control) .worker else .control;
        try expectRejectedReplayDetach(service, lanes.roles(), hooks, a, b);
        try t.expect(lane.role != role);
        lane.role = role;
    }
    var wrong_hooks = hooks;
    wrong_hooks.context = &foreign;
    try expectRejectedReplayDetach(service, lanes.roles(), wrong_hooks, a, b);
    wrong_hooks = hooks;
    wrong_hooks.checkpoint = Probe.foreignCheckpoint;
    try expectRejectedReplayDetach(service, lanes.roles(), wrong_hooks, a, b);
    wrong_hooks = hooks;
    wrong_hooks.clock = Probe.foreignClock;
    try expectRejectedReplayDetach(service, lanes.roles(), wrong_hooks, a, b);
    service.offline_causal_replay = null;
    try expectRejectedReplayDetach(service, lanes.roles(), hooks, a, b);
    service.offline_causal_replay = hooks;
    service.offline_causal_replay.?.context = &foreign;
    try expectRejectedReplayDetach(service, lanes.roles(), hooks, a, b);
    service.offline_causal_replay = hooks;
    service.offline_causal_replay.?.checkpoint = Probe.foreignCheckpoint;
    try expectRejectedReplayDetach(service, lanes.roles(), hooks, a, b);
    service.offline_causal_replay = hooks;
    service.offline_causal_replay.?.clock = Probe.foreignClock;
    try expectRejectedReplayDetach(service, lanes.roles(), hooks, a, b);
    service.offline_causal_replay = hooks;
    service.replay_mode = true;
    try expectRejectedReplayDetach(service, lanes.roles(), hooks, a, b);
    service.replay_mode = false;
    service.public_causal_consumed_sink = .{ .context = &probe, .emit = Probe.emit };
    try expectRejectedReplayDetach(service, lanes.roles(), hooks, a, b);
    service.public_causal_consumed_sink = null;

    const Fault = enum { missing_control, control_collector, control_index, control_generation, render_binding, missing_observer, observer_context, observer_index, observer_generation, observer_emit, observer_checkpoint };
    const control = b.order_control;
    const observer = b.consume_observer;
    inline for (std.meta.tags(Fault)) |fault| {
        switch (fault) {
            .missing_control => b.order_control = null,
            .control_collector => b.order_control.?.collector = &other.control.collector,
            .control_index => b.order_control.?.index = first.index,
            .control_generation => b.order_control.?.generation += 1,
            .render_binding => b.order_render = .{ .collector = &lanes.render.collector, .index = second.index, .generation = second.generation },
            .missing_observer => b.consume_observer = null,
            .observer_context => b.consume_observer.?.context = &foreign,
            .observer_index => b.consume_observer.?.index = first.index,
            .observer_generation => b.consume_observer.?.generation += 1,
            .observer_emit => b.consume_observer.?.emit = Probe.emit,
            .observer_checkpoint => b.consume_observer.?.checkpoint = Probe.ringCheckpoint,
        }
        // A bad later slot cannot clear any binding in the earlier good slot.
        // The helper also verifies every corrupted value is left untouched.
        try expectRejectedReplayDetach(service, lanes.roles(), hooks, a, b);
        b.order_control = control;
        b.order_render = null;
        b.consume_observer = observer;
    }
    // Restoration above is test-only corruption cleanup, never a live repair.
    try service.detachOrderSemanticReplayQuiescent(lanes.roles(), hooks);
    try t.expect(service.prerequisite_order == null);
    try t.expectEqual(stream.OrderAttachmentMode.prerequisite, service.prerequisite_order_mode);
    try t.expect(std.meta.eql(hooks, service.offline_causal_replay.?));
    try t.expect(a.order_control == null and a.order_render == null and a.consume_observer == null);
    try t.expect(b.order_control == null and b.order_render == null and b.consume_observer == null);
    try t.expect(!service.replay_mode and service.public_causal_consumed_sink == null);
    try t.expectError(error.InvalidState, service.detachOrderSemanticReplayQuiescent(lanes.roles(), hooks));
    try service.close(first);
    try service.close(second);
    service.offline_causal_replay = null;
}

// Deterministic overlap at actual hooks. Single test thread serializes Control
// and Render lane producers; it never fabricates a guard or slot descriptor.
const LiveGuardProbe = struct {
    service: *streaming.Service,
    lanes: *Lanes,
    handle: streaming.Handle,
    close_edge: stream.OfflineEdge,
    armed: bool = true,
    close_result: ?stream.Error = null,
    close_succeeded: bool = false,
    points: [64]stream.OfflineCheckpoint = undefined,
    count: usize = 0,
    fn checkpoint(raw: *anyopaque, point: stream.OfflineCheckpoint) void {
        const self: *LiveGuardProbe = @ptrCast(@alignCast(raw));
        switch (point.site) {
            .slot_guard_open, .slot_guard_close, .slot_guard_render_claim, .slot_guard_render_release => {
                self.points[self.count] = point;
                self.count += 1;
            },
            else => return,
        }
        if (self.armed and point.site == .slot_guard_render_claim and point.edge == self.close_edge and point.index == self.handle.index) {
            self.armed = false;
            self.lanes.control.collector.begin(2);
            self.service.close(self.handle) catch |err| {
                self.close_result = err;
                self.lanes.control.collector.end(1);
                return;
            };
            self.close_succeeded = true;
            self.lanes.control.collector.end(0);
        }
    }
};

test "Live guard actual close before CAS skips closed slot and close after CAS sees pin" {
    if (!order.supported_target) return error.SkipZigTest;
    for ([_]stream.OfflineEdge{ .before, .after }) |close_edge| {
        var fixture: Fixture = .{};
        try fixture.initInPlace();
        defer fixture.deinit();
        var lanes: Lanes = .{};
        try lanes.initInPlace();
        const service = fixture.service;
        try service.attachOrderLiveSpanQuiescent(lanes.roles());
        lanes.control.collector.begin(1);
        const handle = try fixture.open(31);
        lanes.control.collector.end(0);
        var probe: LiveGuardProbe = .{ .service = service, .lanes = &lanes, .handle = handle, .close_edge = close_edge };
        service.test_checkpoint_hook = .{ .context = &probe, .call = LiveGuardProbe.checkpoint };
        lanes.render.collector.begin(1);
        service.endRenderSpan(256);
        lanes.render.collector.end(0);
        service.test_checkpoint_hook = null;
        var claims: usize = 0;
        var releases: usize = 0;
        var closes: usize = 0;
        for (probe.points[0..probe.count]) |point| {
            if (point.edge != .after) continue;
            if (point.site == .slot_guard_render_claim) {
                claims += 1;
                try t.expectEqual(@as(u64, 0), point.generation);
                const expected: u64 = if (point.index == handle.index and close_edge == .after) 0 else 2;
                try t.expectEqual(expected, point.value);
            }
            if (point.site == .slot_guard_render_release) {
                releases += 1;
                try t.expectEqual(handle.generation, point.generation);
                try t.expectEqual(@as(u64, 0), point.value);
            }
            if (point.site == .slot_guard_close) {
                closes += 1;
                try t.expectEqual(handle.generation, point.generation);
                try t.expectEqual(@as(u64, if (close_edge == .before) 0 else 1), point.value);
            }
        }
        try t.expectEqual(@as(usize, 2), claims);
        try t.expectEqual(@as(usize, 1), closes);
        if (close_edge == .before) {
            try t.expect(probe.close_succeeded and probe.close_result == null);
            try t.expectEqual(@as(usize, 0), releases);
        } else {
            try t.expect(!probe.close_succeeded);
            try t.expectEqual(error.DrainPending, probe.close_result.?);
            try t.expectEqual(@as(usize, 1), releases);
            lanes.control.collector.begin(3);
            try service.close(handle);
            lanes.control.collector.end(0);
        }
        try t.expect(!lanes.control.collector.incomplete() and !lanes.render.collector.incomplete());
        try service.detachOrderSemanticSpanQuiescent(lanes.roles());
        try t.expect(!service.live_slot_guard_points);
    }
}

test "Live span visits all 48 closed guards without descriptor reads" {
    if (!order.supported_target) return error.SkipZigTest;
    var p = profile();
    p.max_streams = 48;
    const service = try streaming.Service.create(t.allocator, p);
    defer service.destroy() catch unreachable;
    var lanes: Lanes = .{};
    try lanes.initInPlace();
    try service.attachOrderLiveSpanQuiescent(lanes.roles());
    lanes.render.collector.begin(1);
    service.endRenderSpan(256);
    lanes.render.collector.end(0);
    var claims: usize = 0;
    while (lanes.render.collector.pop()) |record| {
        if (record.site == .service_slot_guard_render_claim and record.edge == .after) {
            try t.expectEqual(@as(u64, @intCast(claims)), record.index);
            try t.expectEqual(@as(u64, 0), record.generation);
            try t.expectEqual(@as(?u64, 2), record.value);
            claims += 1;
        }
    }
    try t.expectEqual(@as(usize, 48), claims);
    try t.expect(!lanes.render.collector.incomplete());
    try service.detachOrderSemanticSpanQuiescent(lanes.roles());
}

const LiveAvailabilityProbe = struct {
    points: [32]stream.OfflineCheckpoint = undefined,
    count: usize = 0,
    overflow: bool = false,
    clock_calls: usize = 0,
    fn hooks(self: *LiveAvailabilityProbe) stream.OfflineReplayHooks {
        return .{ .context = self, .checkpoint = checkpoint, .clock = clock };
    }
    fn checkpoint(raw: *anyopaque, point: stream.OfflineCheckpoint) void {
        const self: *LiveAvailabilityProbe = @ptrCast(@alignCast(raw));
        switch (point.site) {
            .availability_readiness_sequence_before, .availability_readiness_frame, .availability_readiness_control_consumed, .availability_readiness_produced, .availability_readiness_sequence_after => {},
            else => return,
        }
        if (self.count == self.points.len) {
            self.overflow = true;
            return;
        }
        self.points[self.count] = point;
        self.count += 1;
    }
    fn clock(raw: *anyopaque, _: stream.WorkerClockStage, _: u64) stream.OfflineClockSample {
        const self: *LiveAvailabilityProbe = @ptrCast(@alignCast(raw));
        self.clock_calls += 1;
        return .{ .value = 0, .available = false };
    }
    fn orderSite(site: stream.OfflineSite) order.Site {
        return switch (site) {
            .availability_readiness_sequence_before => .service_availability_readiness_sequence_before,
            .availability_readiness_frame => .service_availability_readiness_frame,
            .availability_readiness_control_consumed => .service_availability_readiness_control_consumed,
            .availability_readiness_produced => .service_availability_readiness_produced,
            .availability_readiness_sequence_after => .service_availability_readiness_sequence_after,
            else => unreachable,
        };
    }
};

test "explicit Live attachment exposes exact unobserved supply reads and legacy offline stays silent" {
    if (!order.supported_target) return error.SkipZigTest;
    const Mode = enum { legacy, live_capture, live_replay };
    for ([_]Mode{ .legacy, .live_capture, .live_replay }) |mode| {
        var fixture: Fixture = .{};
        try fixture.initInPlace();
        defer fixture.deinit();
        const service = fixture.service;
        var lanes: Lanes = .{};
        try lanes.initInPlace();
        var probe: LiveAvailabilityProbe = .{};
        const hooks = probe.hooks();
        if (mode == .live_capture)
            service.test_checkpoint_hook = .{ .context = &probe, .call = LiveAvailabilityProbe.checkpoint }
        else
            service.offline_causal_replay = hooks;
        try service.attachRuntime();
        switch (mode) {
            .legacy => try service.attachOrderSemanticReplayQuiescent(lanes.roles(), hooks),
            .live_capture => try service.attachOrderLiveSpanQuiescent(lanes.roles()),
            .live_replay => try service.attachOrderLiveReplayQuiescent(lanes.roles(), hooks),
        }
        try t.expectEqual(mode != .legacy, service.live_availability_points);
        lanes.control.collector.begin(1);
        const handle = try fixture.open(31);
        lanes.control.collector.end(0);
        _ = drain(&lanes.control.collector);
        // Publish a genuine completed empty Render span. The following supply
        // call must retain its actual nonzero sequence/frame, without reloading.
        lanes.render.collector.begin(1);
        service.endRenderSpan(32);
        lanes.render.collector.end(0);
        _ = drain(&lanes.render.collector);
        lanes.control.collector.begin(2);
        const outcome = try service.prefetchLiveV1(handle, 32);
        lanes.control.collector.end(0);
        try t.expect(outcome == .submitted and outcome.submitted != null);
        try t.expect(service.readiness_supply_sink == null and !service.replay_mode);
        const sites = [_]order.Site{ .service_availability_readiness_sequence_before, .service_availability_readiness_frame, .service_availability_readiness_control_consumed, .service_availability_readiness_produced, .service_availability_readiness_sequence_after };
        const values = [_]u64{ 2, 32, 0, 0, 2 };
        var count: usize = 0;
        var previous_sequence: ?u64 = null;
        while (lanes.control.collector.pop()) |record| {
            if (previous_sequence) |previous| try t.expectEqual(previous + 1, record.sequence);
            previous_sequence = record.sequence;
            const site = record.site orelse continue;
            var availability = false;
            for (sites) |candidate| if (candidate == site) {
                availability = true;
                break;
            };
            if (!availability) continue;
            const read_index = (count / 2) % 5;
            const before = count % 2 == 0;
            try t.expectEqual(order.Role.control, record.role);
            try t.expectEqual(@as(u64, 2), record.operation);
            try t.expectEqual(sites[read_index], site);
            try t.expectEqual(if (before) order.Edge.before else .after, record.edge);
            try t.expectEqual(@as(u64, handle.index), record.index);
            try t.expectEqual(handle.generation, record.generation);
            try t.expectEqual(if (before) @as(?u64, null) else values[read_index], record.value);
            if (mode != .legacy) {
                try t.expect(count < probe.count);
                const point = probe.points[count];
                try t.expectEqual(site, LiveAvailabilityProbe.orderSite(point.site));
                try t.expectEqual(before, point.edge == .before);
                try t.expectEqual(record.index, point.index);
                try t.expectEqual(record.generation, point.generation);
                try t.expectEqual(record.value orelse 0, point.value);
            }
            count += 1;
        }
        // One complete prefetch acquire and its nested request acquire.
        try t.expectEqual(@as(usize, 20), count);
        try t.expectEqual(@as(usize, if (mode == .legacy) 0 else 20), probe.count);
        try t.expect(!probe.overflow and probe.clock_calls == 0);
        try t.expect(!lanes.control.collector.incomplete() and !lanes.render.collector.incomplete());
        if (mode == .live_capture)
            try service.detachOrderSemanticSpanQuiescent(lanes.roles())
        else
            try service.detachOrderSemanticReplayQuiescent(lanes.roles(), hooks);
        try t.expect(!service.live_availability_points and !service.live_slot_guard_points);
        service.test_checkpoint_hook = null;
        service.offline_causal_replay = null;
        // Real cancellation/Worker completion/Control return; no fabricated job
        // state or observer outcome is used to release this queued request.
        try service.cancel(handle);
        try t.expect((try service.workerOne()) != null);
        try t.expect((try service.acceptCompletedWithBatch(.{ .accepted_control_frame = 32, .control_tick = 1, .input_order = 0 }, 1)) != null);
        try service.close(handle);
        try service.detachRuntimeQuiescent();
    }
}

test "Live availability flags change only with successful matching attachment and detach" {
    if (!order.supported_target) return error.SkipZigTest;
    var fixture: Fixture = .{};
    try fixture.initInPlace();
    defer fixture.deinit();
    const service = fixture.service;
    var lanes: Lanes = .{};
    try lanes.initInPlace();
    var probe: LiveAvailabilityProbe = .{};
    var foreign: LiveAvailabilityProbe = .{};
    const hooks = probe.hooks();
    service.offline_causal_replay = hooks;
    try t.expectError(error.InvalidState, service.attachOrderLiveSpanQuiescent(lanes.roles()));
    try t.expectError(error.InvalidState, service.attachOrderLiveReplayQuiescent(lanes.roles(), foreign.hooks()));
    try t.expect(service.prerequisite_order == null and !service.live_availability_points and !service.live_slot_guard_points);
    // Malformed pre-attachment state is rejected, not silently rehabilitated.
    service.live_availability_points = true;
    try t.expectError(error.InvalidState, service.attachOrderLiveReplayQuiescent(lanes.roles(), hooks));
    try t.expect(service.prerequisite_order == null and service.live_availability_points and !service.live_slot_guard_points);
    service.live_availability_points = false;
    try service.attachOrderLiveReplayQuiescent(lanes.roles(), hooks);
    try t.expect(service.live_availability_points and service.live_slot_guard_points);
    try t.expectError(error.InvalidState, service.attachOrderLiveReplayQuiescent(lanes.roles(), hooks));
    try t.expectError(error.InvalidState, service.detachOrderSemanticReplayQuiescent(lanes.roles(), foreign.hooks()));
    try t.expect(service.live_availability_points and service.live_slot_guard_points);
    try t.expect(service.prerequisite_order.?.control == lanes.roles().control);
    try service.detachOrderSemanticReplayQuiescent(lanes.roles(), hooks);
    try t.expect(!service.live_availability_points and !service.live_slot_guard_points);
    try t.expect(service.prerequisite_order == null and std.meta.eql(hooks, service.offline_causal_replay.?));
    service.offline_causal_replay = null;
}

const JoinedClockProbe = struct {
    const Item = struct { stage: stream.WorkerClockStage, job: u64, sample: stream.OfflineClockSample, source: stream.TestJoinedClock.Source };
    clock: stream.TestJoinedClock = .{},
    expected: []const Item = &.{},
    fail_at: ?usize = null,
    next_calls: usize = 0,
    observed: [4]Item = undefined,
    observed_count: usize = 0,
    overflow: bool = false,
    fn next(raw: *anyopaque, stage: stream.WorkerClockStage, job: u64) ?stream.OfflineClockSample {
        const self: *JoinedClockProbe = @ptrCast(@alignCast(raw));
        const index = self.next_calls;
        self.next_calls += 1;
        if (self.fail_at == index or index >= self.expected.len) return null;
        const value = self.expected[index];
        if (value.stage != stage or value.job != job) return null;
        return value.sample;
    }
    fn observe(raw: *anyopaque, stage: stream.WorkerClockStage, job: u64, sample: stream.OfflineClockSample) void {
        const self: *JoinedClockProbe = @ptrCast(@alignCast(raw));
        if (self.observed_count == self.observed.len) {
            self.overflow = true;
            return;
        }
        self.observed[self.observed_count] = .{ .stage = stage, .job = job, .sample = sample, .source = self.clock.source };
        self.observed_count += 1;
    }
};

// Actual decode and cancellation jobs exercise the existing Worker clock site.
// This direct Service test proves the sample selection seam only; the separate
// owner root proves authenticated install/retain/clear and real Gate joins.
fn exerciseJoinedClock(probe: *JoinedClockProbe, replay: bool, abort_before: bool, cleanup_job: bool) !void {
    var fixture: Fixture = .{};
    try fixture.initInPlace();
    defer fixture.deinit();
    const service = fixture.service;
    try probe.clock.init(probe, if (replay) JoinedClockProbe.next else null);
    try probe.clock.validateInitial();
    const hook: stream.TestWorkerClockHook = .{ .context = probe, .observe = JoinedClockProbe.observe, .joined = &probe.clock };
    service.test_worker_clock_hook = hook;
    defer service.test_worker_clock_hook = null;
    const handle = try fixture.open(31);
    var closed = false;
    defer if (!closed) service.close(handle) catch @panic("joined clock failed-test Service custody retained");
    const first = (try service.request(handle)).?;
    if (abort_before) probe.clock.abortAfterReturn(); // no Worker has entered yet
    try t.expectEqual(first, (try service.workerOne()).?);
    try t.expectEqual(@as(usize, 2), probe.observed_count);
    const accepted = (try service.acceptCompleted(.{ .accepted_control_frame = 0, .control_tick = 1, .input_order = 0 })).?;
    try t.expectEqual(first, accepted.input.payload.worker.job);
    try t.expectEqual(.ready, accepted.input.payload.worker.state);
    if (cleanup_job) {
        // This is a separate actual cancelled job after proof has already
        // failed. No expected replay clock may be consumed during its cleanup.
        try t.expect(probe.clock.failure != .none);
        const calls_before = probe.next_calls;
        const second = (try service.request(handle)).?;
        try service.cancel(handle);
        try t.expectEqual(second, (try service.workerOne()).?);
        const cancelled = (try service.acceptCompleted(.{ .accepted_control_frame = 0, .control_tick = 2, .input_order = 0 })).?;
        try t.expectEqual(.cancelled, cancelled.input.payload.worker.state);
        try t.expectEqual(calls_before, probe.next_calls);
        try t.expectEqual(@as(usize, 4), probe.observed_count);
        try t.expectEqual(.abort_native, probe.observed[2].source);
        try t.expectEqual(.abort_native, probe.observed[3].source);
    }
    for (probe.observed[0..probe.observed_count]) |value| {
        if (value.source != .replay_input) {
            try t.expectEqual(service.clock != null, value.sample.available);
            if (value.sample.available and value.sample.error_code == 0) try t.expect(value.sample.value != 0);
        }
    }
    try t.expect(!probe.overflow and std.meta.eql(hook, service.test_worker_clock_hook.?));
    try service.close(handle);
    closed = true;
}

test "joined clock abort uses original native samples once and never resumes expected input" {
    var captured: JoinedClockProbe = .{};
    try exerciseJoinedClock(&captured, false, false, false);
    try t.expectEqual(@as(u64, 2), captured.clock.native_attempts);
    try t.expectEqual(.none, captured.clock.failure);
    for (captured.observed[0..2]) |value| try t.expectEqual(.capture_native, value.source);
    var replayed: JoinedClockProbe = .{ .expected = captured.observed[0..2] };
    try exerciseJoinedClock(&replayed, true, false, false);
    try t.expectEqual(@as(u64, 0), replayed.clock.native_attempts);
    try t.expectEqual(@as(usize, 2), replayed.next_calls);
    try t.expectEqual(.none, replayed.clock.failure);
    try t.expectError(error.InvalidState, replayed.clock.validateInitial());
    for (captured.observed[0..2], replayed.observed[0..2]) |actual, fresh| {
        try t.expectEqualDeep(actual.sample, fresh.sample);
        try t.expectEqual(.replay_input, fresh.source);
    }
    for (0..2) |fail_at| {
        var missing: JoinedClockProbe = .{ .expected = captured.observed[0..2], .fail_at = fail_at };
        try exerciseJoinedClock(&missing, true, false, true);
        try t.expectEqual(fail_at + 1, missing.next_calls);
        try t.expectEqual(@as(u64, @intCast(4 - fail_at)), missing.clock.native_attempts);
        try t.expectEqual(.expected_input, missing.clock.failure);
        try t.expectEqual(.abort_native, missing.observed[fail_at].source);
        missing.clock.abortAfterReturn();
        try t.expectEqual(.expected_input, missing.clock.failure); // first cause retained
        try t.expectError(error.InvalidState, missing.clock.init(&missing, JoinedClockProbe.next));
    }
    var host_abort: JoinedClockProbe = .{ .expected = captured.observed[0..2] };
    try exerciseJoinedClock(&host_abort, true, true, true);
    try t.expectEqual(@as(usize, 0), host_abort.next_calls);
    try t.expectEqual(@as(u64, 4), host_abort.clock.native_attempts);
    try t.expectEqual(.host_abort, host_abort.clock.failure);
}

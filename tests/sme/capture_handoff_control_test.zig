//! Focused fixed-lifetime control and producer tests. These do not constitute
//! concurrent file throughput, fresh-owner reconstruction, or device evidence.
const std = @import("std");
const capture = @import("sme-capture-handoff-control");
const rt = @import("bugu_audio").runtime;
const cw = rt.control_frontier_witness;
const sw = rt.stream_acceptance_witness;
const rw = rt.render_causal_witness;
const qw = rt.readiness_witness;
const t = std.testing;
const a = t.allocator;

const Peers = struct {
    owner: u8 = 0,
    pinned: capture.PinFailureAtomic = .{},
    shared: capture.Session = undefined,
    frontier: *cw.Bridge,
    acceptance: *sw.Bridge,
    render: *rw.Bridge,
    readiness: *qw.Bridge,
    cs: cw.Session = undefined,
    ss: sw.Session = undefined,
    rs: rw.Session = undefined,
    qs: qw.Session = undefined,
    fn create(continuous: bool) !*Peers {
        const self = try a.create(Peers);
        errdefer a.destroy(self);
        const frontier = try a.create(cw.Bridge);
        errdefer a.destroy(frontier);
        const acceptance = try a.create(sw.Bridge);
        errdefer a.destroy(acceptance);
        const render = try a.create(rw.Bridge);
        errdefer a.destroy(render);
        const readiness = try a.create(qw.Bridge);
        errdefer a.destroy(readiness);
        self.* = .{ .frontier = frontier, .acceptance = acceptance, .render = render, .readiness = readiness };
        frontier.* = .{};
        acceptance.* = .{};
        render.* = .{};
        readiness.* = .{};
        self.shared = try self.pinned.initExclusive(726);
        if (continuous) {
            try frontier.configureContinuous(self.shared);
            try acceptance.configureContinuous(self.shared);
            try render.configureContinuous(self.shared);
            try readiness.configureContinuous(self.shared);
        }
        readiness.capture_acquisitions = true;
        self.cs = try frontier.attachAtBoundary(&self.owner, 1, 726);
        self.ss = try acceptance.attachAtBoundary(&self.owner, 2, 726);
        const fp: rw.ControlSession = .{ .incarnation = self.cs.incarnation, .generation = self.cs.generation, .owner_identity = self.cs.owner_identity, .interval_id = 726 };
        const ap: rw.ControlSession = .{ .incarnation = self.ss.incarnation, .generation = self.ss.generation, .owner_identity = self.ss.owner_identity, .interval_id = 726 };
        self.rs = try render.attachQuiescent(&self.owner, .{ .interval_id = 726, .renderer_identity = 3, .control_frontier = fp, .stream_acceptance = ap, .music_handle_incarnation = 1, .music_context = 1, .sample_rate = 48000, .channels = 2, .initial_frame = 0, .initial_call_sequence = 0, .initial_gate = 0, .transport_epoch = 1, .asset_generation = 1 });
        self.qs = try readiness.attachAtBoundary(&self.owner, .{ .interval_id = 726, .control_frontier = fp, .stream_acceptance = ap, .render_incarnation = self.rs.incarnation, .render_generation = self.rs.generation, .renderer_identity = 3, .music_handle_incarnation = 1, .music_context = 1, .transport_epoch = 1, .asset_generation = 1, .bank_hash = .{1} ** 32, .profile_hash = .{2} ** 32, .initial_frame = 0, .initial_gate = 0, .initial_call_sequence = 0, .initial_observation_sequence = 0 }, frontier, acceptance);
        return self;
    }
    fn drain(self: *Peers) !void {
        while (try self.frontier.pop(self.cs)) |_| {}
        while (try self.acceptance.pop(self.ss)) |_| {}
        while (try self.render.pop(self.rs)) |_| {}
        while (try self.readiness.pop(self.qs)) |_| {}
    }
    fn finish(self: *Peers) !void {
        try self.readiness.closeAtBoundary(self.qs, &self.owner, self.render.frame, self.render.last_complete_sequence, self.render.gate, self.render.gate * 2);
        try self.drain();
        try self.readiness.detachAtBoundary(self.qs, &self.owner);
        try self.render.closeQuiescent(self.rs, &self.owner, self.render.frame, self.render.last_complete_sequence, self.render.gate);
        try self.frontier.closeAtBoundary(self.cs, &self.owner);
        try self.acceptance.closeAtBoundary(self.ss, &self.owner);
        try self.drain();
        try self.render.detachQuiescent(self.rs, &self.owner);
        try self.frontier.detachAtBoundary(self.cs, &self.owner);
        try self.acceptance.detachAtBoundary(self.ss, &self.owner);
    }
    fn destroy(self: *Peers) void {
        a.destroy(self.frontier);
        a.destroy(self.acceptance);
        a.destroy(self.render);
        a.destroy(self.readiness);
        a.destroy(self);
    }
};

test "continuous shared state is one-shot address pinned and exact-token checked" {
    var pinned: capture.PinFailureAtomic = .{};
    try t.expectError(error.InvalidState, pinned.initExclusive(0));
    const session = try pinned.initExclusive(19);
    try t.expectError(error.InvalidState, pinned.initExclusive(19));
    try capture.validate(session);
    var copied = pinned;
    var forged = session;
    forged.state = &copied;
    try t.expectError(error.StaleSession, capture.validate(forged));
    inline for (.{ "version", "incarnation", "interval_id", "event_limit" }) |field| {
        forged = session;
        @field(forged.descriptor, field) += 1;
        try t.expectError(error.StaleSession, capture.validate(forged));
        try t.expectError(error.StaleSession, capture.fail(forged, .writer_failure));
        try t.expect(!capture.sameSession(session, forged));
    }
    try t.expectEqual(capture.Failure.none, try capture.failure(session));
    var other: capture.PinFailureAtomic = .{};
    const other_session = try other.initExclusive(19);
    try t.expect(!capture.sameSession(session, other_session));
    try t.expectError(error.StaleSession, capture.validatePeers(session, other_session));
    try t.expectError(error.InvalidState, capture.validatePeers(session, null));
    try t.expectError(error.InvalidState, capture.validatePeers(null, session));
    try capture.validatePeers(null, null);
}

test "failure first reason and producer acknowledgement stay immutable" {
    var pinned: capture.PinFailureAtomic = .{};
    const session = try pinned.initExclusive(20);
    try t.expectError(error.InvalidState, capture.acknowledgeProducer(session, .render, .{ .events_attempted = 1, .events_published = 1 }));
    try capture.fail(session, .writer_failure);
    try capture.fail(session, .queue_full);
    try t.expectEqual(capture.Failure.writer_failure, try capture.failure(session));
    try t.expectError(error.InvalidState, capture.acknowledgeProducer(session, .render, .{ .events_attempted = 0, .events_published = 1 }));
    try capture.acknowledgeProducer(session, .render, .{ .events_attempted = 4, .events_published = 3 });
    try capture.acknowledgeProducer(session, .render, .{ .events_attempted = 6, .events_published = 5 });
    try t.expectEqual(@as(u64, 4), (try capture.acknowledgement(session, .render)).?.events_attempted);
    try t.expectEqual(@as(u64, 3), (try capture.acknowledgement(session, .render)).?.events_published);
    try t.expect((try capture.acknowledgement(session, .frontier)) == null);
}

test "writer failure is immediately visible but all producer acks wait for operation end" {
    const peers = try Peers.create(true);
    defer peers.destroy();
    peers.frontier.beginTick(peers.cs, 1, 1);
    peers.acceptance.beginTick(peers.ss, 1, 1);
    peers.readiness.beginTick(1, 1);
    try t.expect(peers.readiness.beginAcquisition(.plan_phase, .{ .index = 0, .generation = 0 }, 0) != null);
    try t.expect(peers.render.beginCall(1, 0, 16, 2, true, true));
    try t.expect(peers.render.reserveFrontier() != null);
    try capture.fail(peers.shared, .writer_failure);
    try t.expect((try peers.frontier.status(peers.cs)).incomplete);
    try t.expect((try peers.acceptance.status(peers.ss)).incomplete);
    try t.expect((try peers.readiness.status(peers.qs)).incomplete);
    try t.expect((try peers.render.status(peers.rs)).incomplete);
    inline for (std.meta.tags(capture.Producer)) |producer| try t.expect((try capture.acknowledgement(peers.shared, producer)) == null);
    peers.readiness.finishAcquisition();
    peers.render.finishFrontier();
    inline for (std.meta.tags(capture.Producer)) |producer| try t.expect((try capture.acknowledgement(peers.shared, producer)) == null);
    peers.readiness.endTick(null);
    peers.frontier.endTick(peers.cs, 1, .prepare, null);
    peers.acceptance.endTick(peers.ss, 1, .prepare, null);
    peers.render.endCall(16, true, 0, 2);
    inline for (std.meta.tags(capture.Producer)) |producer| try t.expect((try capture.acknowledgement(peers.shared, producer)) != null);
    const count = peers.render.write_cursor.load(.acquire);
    try t.expect(peers.render.beginCall(3, 16, 16, 2, true, true));
    peers.render.endCall(32, true, 0, 4);
    peers.frontier.beginTick(peers.cs, 2, 2);
    peers.acceptance.beginTick(peers.ss, 2, 2);
    peers.readiness.beginTick(2, 2);
    try t.expectEqual(count, peers.render.write_cursor.load(.acquire));
    try t.expect(peers.frontier.tick_open and peers.acceptance.tick_open and peers.readiness.tick_open);
    peers.readiness.endTick(null);
    peers.frontier.endTick(peers.cs, 2, .prepare, null);
    peers.acceptance.endTick(peers.ss, 2, .prepare, null);
    try t.expectError(error.InvalidState, peers.frontier.detachAtBoundary(peers.cs, &peers.owner));
    try peers.finish();
    try t.expect((try peers.frontier.terminal(peers.cs)).?.incomplete);
    try t.expect((try peers.acceptance.terminal(peers.ss)).?.incomplete);
    try t.expect((try peers.readiness.terminal(peers.qs)).?.incomplete);
    try t.expect((try peers.render.terminal(peers.rs)).?.incomplete);
}

test "continuous bridge handles freeze through attachment and cannot restart capture" {
    const peers = try Peers.create(true);
    defer peers.destroy();
    try t.expectError(error.InvalidState, peers.frontier.configureContinuous(null));
    try t.expectError(error.InvalidState, peers.acceptance.configureContinuous(null));
    try t.expectError(error.InvalidState, peers.render.configureContinuous(null));
    try t.expectError(error.InvalidState, peers.readiness.configureContinuous(null));
    try peers.finish();
    try t.expect((try peers.frontier.continuousSession()) == null);
    try t.expect((try peers.acceptance.continuousSession()) == null);
    try t.expect((try peers.readiness.continuousSession()) == null);
    try t.expect((try peers.render.continuousSession()) == null);
    try t.expectError(error.InvalidState, peers.frontier.configureContinuous(peers.shared));
    try t.expectError(error.InvalidState, peers.acceptance.configureContinuous(peers.shared));
    try t.expectError(error.InvalidState, peers.render.configureContinuous(peers.shared));
    try t.expectError(error.InvalidState, peers.readiness.configureContinuous(peers.shared));
    try peers.frontier.configureContinuous(null);
    const next = try peers.frontier.attachAtBoundary(&peers.owner, 1, 727);
    try t.expectError(error.StaleSession, peers.frontier.status(peers.cs));
    try peers.frontier.closeAtBoundary(next, &peers.owner);
    try peers.frontier.detachAtBoundary(next, &peers.owner);
}

test "continuous stop fails capture and never closes a live producer" {
    const peers = try Peers.create(true);
    defer peers.destroy();
    try peers.render.requestStop(peers.rs);
    try t.expectEqual(capture.Failure.cancelled, try capture.failure(peers.shared));
    try t.expect(peers.render.beginCall(1, 0, 16, 2, true, true));
    try t.expect((try capture.acknowledgement(peers.shared, .render)) == null);
    try t.expect(!(try peers.render.status(peers.rs)).closed);
    try t.expect((try peers.render.terminal(peers.rs)) == null);
    try peers.frontier.requestStop(peers.cs);
    peers.frontier.beginTick(peers.cs, 1, 1);
    try t.expect((try capture.acknowledgement(peers.shared, .frontier)) == null);
    try t.expect(!(try peers.frontier.status(peers.cs)).closed);
    peers.render.endCall(16, true, 0, 2);
    peers.frontier.endTick(peers.cs, 1, .prepare, null);
    try peers.finish();
}

test "continuous readiness and Render exceed legacy lifetime without rotating bridges" {
    const peers = try Peers.create(true);
    defer peers.destroy();
    for (0..2500) |i| {
        const n: u64 = @intCast(i);
        peers.frontier.beginTick(peers.cs, n + 1, n + 1);
        peers.acceptance.beginTick(peers.ss, n + 1, n + 1);
        peers.readiness.beginTick(n + 1, n + 1);
        peers.readiness.endTick(null);
        peers.frontier.endTick(peers.cs, n + 1, .prepare, null);
        peers.acceptance.endTick(peers.ss, n + 1, .prepare, null);
        try t.expect(peers.render.beginCall(n * 2 + 1, n, 1, 2, true, true));
        peers.render.endCall(n + 1, true, 0, n * 2 + 2);
        try peers.drain();
    }
    try t.expectEqual(@as(u64, 5000), (try peers.readiness.status(peers.qs)).events_published);
    try t.expectEqual(@as(u64, 5000), (try peers.render.status(peers.rs)).events_published);
    try t.expectEqual(capture.Failure.none, try capture.failure(peers.shared));
    try peers.finish();
    try t.expect(!(try peers.readiness.terminal(peers.qs)).?.incomplete);
    try t.expect(!(try peers.render.terminal(peers.rs)).?.incomplete);
}

test "legacy Control streams retain no 4096 lifetime cap" {
    const peers = try Peers.create(false);
    defer peers.destroy();
    for (0..2500) |i| {
        const n: u64 = @intCast(i + 1);
        peers.frontier.beginTick(peers.cs, n, n);
        peers.acceptance.beginTick(peers.ss, n, n);
        peers.frontier.endTick(peers.cs, n, .prepare, null);
        peers.acceptance.endTick(peers.ss, n, .prepare, null);
        try peers.drain();
    }
    try t.expectEqual(@as(u64, 5000), (try peers.frontier.status(peers.cs)).events_published);
    try t.expectEqual(@as(u64, 5000), (try peers.acceptance.status(peers.ss)).events_published);
    try peers.finish();
    try t.expect(!(try peers.frontier.terminal(peers.cs)).?.incomplete);
    try t.expect(!(try peers.acceptance.terminal(peers.ss)).?.incomplete);
}

test "continuous frontier fixed event budget cannot reset by draining" {
    const peers = try Peers.create(true);
    defer peers.destroy();
    var tick: u64 = 1;
    while (tick <= capture.event_limit / 2) : (tick += 1) {
        peers.frontier.beginTick(peers.cs, tick, tick);
        peers.frontier.endTick(peers.cs, tick, .prepare, null);
        while (try peers.frontier.pop(peers.cs)) |_| {}
    }
    try t.expectEqual(capture.event_limit, (try peers.frontier.status(peers.cs)).events_published);
    peers.frontier.beginTick(peers.cs, tick, tick);
    peers.frontier.endTick(peers.cs, tick, .prepare, null);
    const status = try peers.frontier.status(peers.cs);
    try t.expectEqual(cw.Failure.capture_budget, status.failure);
    try t.expectEqual(capture.event_limit + 1, status.events_attempted);
    try t.expectEqual(capture.event_limit, status.events_published);
    try t.expect((try capture.acknowledgement(peers.shared, .frontier)) != null);
    try peers.finish();
}

test "continuous checked attempt exhaustion stays failed through quiescent close" {
    const peers = try Peers.create(true);
    defer peers.destroy();
    peers.render.producer_attempted = std.math.maxInt(u64);
    peers.render.events_attempted.store(std.math.maxInt(u64), .release);
    try t.expect(peers.render.beginCall(1, 0, 16, 2, true, true));
    peers.render.endCall(16, true, 0, 2);
    try t.expectEqual(rw.Failure.counter_exhausted, (try peers.render.status(peers.rs)).failure);
    try t.expectEqual(std.math.maxInt(u64), (try peers.render.status(peers.rs)).events_attempted);
    try peers.finish();
    try t.expect((try peers.render.terminal(peers.rs)).?.incomplete);
}

test "attached capture descriptor ignores later detached configuration edits" {
    const peers = try Peers.create(true);
    defer peers.destroy();
    var other: capture.PinFailureAtomic = .{};
    const other_session = try other.initExclusive(726);
    peers.frontier.configured_continuous = other_session;
    peers.acceptance.configured_continuous = other_session;
    peers.readiness.configured_continuous = other_session;
    peers.render.configured_continuous = other_session;
    try capture.fail(other_session, .writer_failure);
    try t.expectEqualDeep(peers.shared.descriptor, (try peers.frontier.continuousDescriptor()).?);
    try t.expectEqualDeep(peers.shared.descriptor, (try peers.acceptance.continuousDescriptor()).?);
    try t.expectEqualDeep(peers.shared.descriptor, (try peers.readiness.continuousDescriptor()).?);
    try t.expectEqualDeep(peers.shared.descriptor, (try peers.render.continuousDescriptor()).?);
    try t.expect(!(try peers.frontier.status(peers.cs)).incomplete);
    try t.expect(!(try peers.acceptance.status(peers.ss)).incomplete);
    try t.expect(!(try peers.readiness.status(peers.qs)).incomplete);
    try t.expect(!(try peers.render.status(peers.rs)).incomplete);
    try peers.finish();
    try t.expect(peers.frontier.continuous == null and peers.acceptance.continuous == null and peers.readiness.continuous == null and peers.render.continuous == null);
    try t.expect((try peers.frontier.continuousDescriptor()) == null);
    try t.expectError(error.InvalidState, peers.frontier.configureContinuous(peers.shared));
}

test "pre-existing shared failure waits for all admitted producer operations" {
    const peers = try Peers.create(true);
    defer peers.destroy();
    try capture.fail(peers.shared, .writer_failure);
    peers.frontier.beginTick(peers.cs, 1, 1);
    peers.acceptance.beginTick(peers.ss, 1, 1);
    peers.readiness.beginTick(1, 1);
    try t.expect(peers.render.beginCall(1, 0, 16, 2, true, true));
    inline for (std.meta.tags(capture.Producer)) |producer| try t.expect((try capture.acknowledgement(peers.shared, producer)) == null);
    try t.expect(peers.render.call_open and peers.frontier.tick_open and peers.acceptance.tick_open and peers.readiness.tick_open);
    peers.readiness.endTick(null);
    peers.frontier.endTick(peers.cs, 1, .prepare, null);
    peers.acceptance.endTick(peers.ss, 1, .prepare, null);
    peers.render.endCall(16, true, 0, 2);
    inline for (std.meta.tags(capture.Producer)) |producer| {
        const ack = (try capture.acknowledgement(peers.shared, producer)).?;
        try t.expectEqual(@as(u64, 0), ack.events_attempted);
        try t.expectEqual(@as(u64, 0), ack.events_published);
    }
    try peers.finish();
}

test "detached bridge retains no borrowed capture state after state release" {
    const bridge = try a.create(cw.Bridge);
    defer a.destroy(bridge);
    bridge.* = .{};
    const pinned = try a.create(capture.PinFailureAtomic);
    pinned.* = .{};
    const shared = try pinned.initExclusive(729);
    try bridge.configureContinuous(shared);
    var owner: u8 = 0;
    const session = try bridge.attachAtBoundary(&owner, 1, 729);
    try t.expect(bridge.configured_continuous == null);
    try bridge.closeAtBoundary(session, &owner);
    try bridge.detachAtBoundary(session, &owner);
    a.destroy(pinned);
    try t.expect((try bridge.continuousSession()) == null);
    try t.expect((try bridge.continuousDescriptor()) == null);
    const legacy = try bridge.attachAtBoundary(&owner, 1, 730);
    try bridge.closeAtBoundary(legacy, &owner);
    try bridge.detachAtBoundary(legacy, &owner);
}

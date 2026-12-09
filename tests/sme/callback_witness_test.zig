//! Author tests for metadata-only callback evidence. Every PCM frame and
//! Render frontier comes from the production renderer and fixed-quantum FIFO.
//! These tests do not create a recording/replay profile or infer Control order.
const std = @import("std");
const audio = @import("bugu_audio");
const witness = @import("sme-render-witness");
const runtime = audio.runtime;
const t = std.testing;
const a = t.allocator;

const Fixture = struct {
    control: *runtime.ControlRuntime,
    renderer: *runtime.RuntimeRenderer,
    owner: runtime.SampleOwner,
    samples: [128]f32,
    group: runtime.GroupHandle,
    adapter: audio.device.RuntimeFixedQuantumAdapter,

    fn create() !*Fixture {
        const self = try a.create(Fixture);
        errdefer a.destroy(self);
        self.control = try runtime.ControlRuntime.create(a);
        errdefer a.destroy(self.control);
        self.renderer = try a.create(runtime.RuntimeRenderer);
        errdefer a.destroy(self.renderer);
        self.renderer.initInPlace(self.control, 48_000);
        for (&self.samples, 0..) |*sample, i| sample.* = @as(f32, @floatFromInt(i % 59 + 1)) / 128;
        self.owner = try runtime.SampleOwner.init(&self.samples);
        self.group = try self.control.prepareMusicGroup(.{
            .segment = 1,
            .generation = 1,
            .layout = runtime.channel_layout.stereo,
            .layers = &.{.{ .owner = &self.owner, .layout = runtime.channel_layout.stereo, .generation = 1 }},
            .loop = .{ .start = 0, .end = 64 },
        }, runtime.channel_layout.stereo, 48_000);
        const block = try self.control.prepareSchedule(0, 1, &.{.{
            .identity = .{
                .command_id = 1,
                .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(1), .plan_id = @enumFromInt(1), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(1), .asset_generation = @enumFromInt(1) },
                .phase_order = 0,
                .execute_frame = 0,
                .group_id = 1,
            },
            .payload = .{ .group_start = .{ .group = self.group } },
        }});
        try self.control.submitSchedule(block);
        _ = try self.control.controlTick(runtime.max_control_drain);
        self.adapter = try audio.device.RuntimeFixedQuantumAdapter.init(self.renderer, 32, 2);
        var startup: [64]f32 = undefined;
        try self.adapter.renderChecked(&startup, 32);
        _ = try self.control.controlTick(runtime.max_control_drain);
        const result = (try self.control.scheduleResult(block)).?;
        try t.expectEqual(@as(u64, 0), result.receipts[0].executed_frame);
        try self.control.releaseSchedule(block);
        return self;
    }

    fn destroy(self: *Fixture) void {
        self.control.submitShutdown() catch unreachable;
        _ = self.control.controlTick(runtime.max_control_drain) catch unreachable;
        // An arbitrary output length may consume only old pending PCM, even
        // after Control has published shutdown. Stop the offline producer,
        // discard its actual queued tail, then execute real teardown quanta.
        const token = self.renderer.acquireDeviceQuiescence() catch unreachable;
        _ = self.adapter.changeEpoch(self.adapter.device_epoch + 1) catch unreachable;
        for (0..2) |_| {
            self.adapter.drainShutdownQuiescent(token) catch unreachable;
            _ = self.control.controlTick(runtime.max_control_drain) catch unreachable;
        }
        self.renderer.releaseDeviceQuiescence(token) catch unreachable;
        t.expectEqual(@as(usize, 0), self.renderer.activeVoiceCount()) catch unreachable;
        t.expectEqual(@as(u32, 0), self.control.telemetry().live_instances) catch unreachable;
        self.control.releaseMusicGroup(self.group) catch unreachable;
        self.owner.retire();
        self.control.destroy() catch unreachable;
        t.expect(self.owner.canDestroy()) catch unreachable;
        a.destroy(self.renderer);
        a.destroy(self.control);
        a.destroy(self);
    }
};

fn attach(adapter: *audio.device.RuntimeFixedQuantumAdapter, bridge: *witness.Bridge) !witness.Session {
    const token = try adapter.renderer.acquireDeviceQuiescence();
    defer adapter.renderer.releaseDeviceQuiescence(token) catch unreachable;
    return adapter.attachWitnessQuiescent(bridge, token);
}

fn closeAndDetach(adapter: *audio.device.RuntimeFixedQuantumAdapter, bridge: *witness.Bridge, session: witness.Session) void {
    const token = adapter.renderer.acquireDeviceQuiescence() catch unreachable;
    defer adapter.renderer.releaseDeviceQuiescence(token) catch unreachable;
    adapter.closeWitnessQuiescent(token) catch unreachable;
    while ((bridge.pop(session) catch unreachable) != null) {}
    adapter.detachWitnessQuiescent(token) catch unreachable;
}

fn sameAudio(actual: *Fixture, plain: *Fixture, frames: u32) !void {
    var expected: [4096]f32 = undefined;
    var observed: [4098]f32 = @splat(-999);
    const samples: usize = @as(usize, frames) * 2;
    try t.expect(samples <= expected.len);
    try plain.adapter.renderChecked(expected[0..samples], frames);
    try actual.adapter.renderChecked(observed[1..][0..samples], frames);
    try t.expectEqualSlices(f32, expected[0..samples], observed[1..][0..samples]);
    try t.expectEqual(@as(f32, -999), observed[0]);
    try t.expectEqual(@as(f32, -999), observed[samples + 1]);
    try t.expectEqualDeep(plain.adapter.accounting(), actual.adapter.accounting());
    try t.expectEqual(plain.renderer.renderFrame(), actual.renderer.renderFrame());
    try t.expectEqualDeep(plain.renderer.callObservation(), actual.renderer.callObservation());
    const accounting = actual.adapter.accounting();
    try t.expectEqual(accounting.generated_frames, accounting.submitted_frames + accounting.pending_frames + accounting.flushed_frames);
}

fn drain(bridge: *witness.Bridge, session: witness.Session, events: []witness.Event) ![]witness.Event {
    var count: usize = 0;
    while (try bridge.pop(session)) |event| {
        if (count == events.len) return error.UnexpectedEvidenceCount;
        events[count] = event;
        count += 1;
    }
    return events[0..count];
}

test "callback witness distinguishes a short callback pending-only delivery and several real generated quanta" {
    const actual = try Fixture.create();
    defer actual.destroy();
    const plain = try Fixture.create();
    defer plain.destroy();
    var bridge: witness.Bridge = .{};
    const session = try attach(&actual.adapter, &bridge);
    defer closeAndDetach(&actual.adapter, &bridge, session);
    var storage: [witness.slot_capacity]witness.Event = undefined;
    const origin = actual.renderer.renderFrame();

    try sameAudio(actual, plain, 1);
    const short = try drain(&bridge, session, &storage);
    try t.expectEqual(@as(usize, 4), short.len);
    for ([_]witness.Kind{ .callback_enter, .quantum_enter, .quantum_complete, .callback_complete }, short, 0..) |kind, event, i| {
        try t.expectEqual(kind, event.kind);
        try t.expectEqual(@as(u64, i + 1), event.sequence);
        try t.expectEqual(witness.Source.adapter_call, event.source);
        try t.expectEqual(session.incarnation, event.incarnation);
        try t.expectEqual(session.generation, event.generation);
        try t.expectEqual(@as(u64, 1), event.callback_index);
        try t.expectEqual(@as(u16, 2), event.channels);
    }
    try t.expectEqual(origin, short[1].observation.render_frame);
    try t.expectEqual(origin + 32, short[2].observation.render_frame);
    try t.expectEqual(short[1].observation.render_call_sequence + 2, short[2].observation.render_call_sequence);
    try t.expectEqual(@as(u32, 32), short[2].requested_frames);
    try t.expectEqual(@as(u32, 1), short[3].requested_frames);
    try t.expectEqual(@as(u64, 31), short[3].observation.pending_frames);
    try t.expectEqual(.unavailable, short[3].observation.delivery.quality);

    try sameAudio(actual, plain, 7);
    const pending = try drain(&bridge, session, &storage);
    try t.expectEqual(@as(usize, 2), pending.len);
    try t.expectEqual(witness.Kind.callback_enter, pending[0].kind);
    try t.expectEqual(witness.Kind.callback_complete, pending[1].kind);
    try t.expectEqual(@as(u64, 2), pending[1].callback_index);
    try t.expectEqual(@as(u64, 1), pending[1].quantum_index);
    try t.expectEqual(origin + 32, pending[1].observation.render_frame);
    try t.expectEqual(@as(u64, 24), pending[1].observation.pending_frames);

    try sameAudio(actual, plain, 89); // 24 pending + 65 requested: three quanta.
    const many = try drain(&bridge, session, &storage);
    try t.expectEqual(@as(usize, 8), many.len);
    for (many, 0..) |event, i| {
        try t.expectEqual(@as(u64, i + 7), event.sequence);
        try t.expectEqual(@as(u64, 3), event.callback_index);
    }
    for (0..3) |i| {
        const enter = many[1 + 2 * i];
        const complete = many[2 + 2 * i];
        try t.expectEqual(witness.Kind.quantum_enter, enter.kind);
        try t.expectEqual(witness.Kind.quantum_complete, complete.kind);
        try t.expectEqual(@as(u64, i + 2), complete.quantum_index);
        try t.expectEqual(enter.observation.render_frame + 32, complete.observation.render_frame);
        try t.expectEqual(enter.observation.render_call_sequence + 2, complete.observation.render_call_sequence);
    }
    try t.expectEqual(origin + 128, many[7].observation.render_frame);
    try t.expectEqual(@as(u64, 31), many[7].observation.pending_frames);
    const status = try bridge.status(session);
    try t.expectEqual(@as(u64, 3), status.callbacks_completed);
    try t.expectEqual(@as(u64, 4), status.quanta_completed);
    try t.expectEqual(@as(u64, 14), status.events_consumed);
    try t.expectEqual(witness.Failure.none, status.failure);
    try t.expect(try bridge.terminal(session) == null);
}

test "callback witness full ring can retain quantum entry without completion while audio and terminal still progress" {
    const actual = try Fixture.create();
    defer actual.destroy();
    const plain = try Fixture.create();
    defer plain.destroy();
    var bridge: witness.Bridge = .{};
    const session = try attach(&actual.adapter, &bridge);
    defer closeAndDetach(&actual.adapter, &bridge, session);
    try t.expectEqual(@as(usize, 0), witness.sample_capacity);
    try sameAudio(actual, plain, 1024); // 1 callback + 32 quantum pairs + return.
    const full = try bridge.status(session);
    try t.expectEqual(@as(u64, 66), full.events_attempted);
    try t.expectEqual(@as(u64, witness.slot_capacity), full.events_published);
    try t.expectEqual(@as(u64, 2), full.dropped_events);
    try t.expectEqual(witness.Failure.queue_full, full.failure);
    try t.expectEqual(@as(u64, 32), full.quanta_completed);
    try t.expect(!full.closed);
    try bridge.requestStop(session);
    try t.expect(try bridge.terminal(session) == null);
    const frame = actual.renderer.renderFrame();
    try sameAudio(actual, plain, 1); // Actual next producer entry acknowledges.
    const terminal = (try bridge.terminal(session)).?;
    try t.expect(terminal.incomplete);
    try t.expectEqual(witness.Failure.queue_full, terminal.failure);
    try t.expectEqual(witness.CloseReason.producer_boundary, terminal.reason);
    try t.expectEqual(frame, terminal.observation.render_frame);
    try t.expectEqual(frame + 32, actual.renderer.renderFrame());
    try t.expectEqual(@as(u64, 66), terminal.events_attempted);
    var storage: [witness.slot_capacity]witness.Event = undefined;
    const prefix = try drain(&bridge, session, &storage);
    try t.expectEqual(witness.slot_capacity, prefix.len);
    try t.expectEqual(witness.Kind.quantum_enter, prefix[prefix.len - 1].kind);
    try t.expectEqual(@as(u64, 32), prefix[prefix.len - 1].quantum_index);
    try sameAudio(actual, plain, 97); // Stop ended evidence; music keeps playing.
    try t.expectEqualDeep(terminal, (try bridge.terminal(session)).?);
    try t.expectEqual(witness.Failure.queue_full, (try bridge.status(session)).failure);
    try t.expect(try bridge.pop(session) == null);
}

test "callback witness delayed consumer release permits new events but never repairs previous loss" {
    const actual = try Fixture.create();
    defer actual.destroy();
    const plain = try Fixture.create();
    defer plain.destroy();
    var bridge: witness.Bridge = .{};
    const session = try attach(&actual.adapter, &bridge);
    defer closeAndDetach(&actual.adapter, &bridge, session);
    for (0..17) |_| try sameAudio(actual, plain, 32);
    try t.expectEqual(witness.Failure.queue_full, (try bridge.status(session)).failure);
    var storage: [witness.slot_capacity]witness.Event = undefined;
    const retained = try drain(&bridge, session, &storage);
    try t.expectEqual(witness.slot_capacity, retained.len);
    const copied = retained[0];
    try sameAudio(actual, plain, 32);
    const after = try drain(&bridge, session, &storage);
    try t.expectEqual(@as(usize, 4), after.len);
    try t.expectEqual(@as(u64, 69), after[0].sequence); // Four dropped attempts.
    try t.expectEqual(@as(u64, 18), after[0].callback_index);
    try t.expectEqual(@as(u64, 1), copied.sequence); // Value, never a slot lease.
    try bridge.requestStop(session);
    try sameAudio(actual, plain, 1);
    const terminal = (try bridge.terminal(session)).?;
    try t.expect(terminal.incomplete);
    try t.expectEqual(witness.Failure.queue_full, terminal.failure);
    try t.expectEqual(@as(u64, 4), terminal.dropped_events);
}

test "callback witness stop request needs a real next callback or explicit authenticated quiescence" {
    const actual = try Fixture.create();
    defer actual.destroy();
    const plain = try Fixture.create();
    defer plain.destroy();
    var bridge: witness.Bridge = .{};
    const session = try attach(&actual.adapter, &bridge);
    defer closeAndDetach(&actual.adapter, &bridge, session);
    try sameAudio(actual, plain, 1);
    try bridge.requestStop(session);
    for (0..8) |_| {
        try t.expect(!(try bridge.status(session)).closed);
        try t.expect(try bridge.terminal(session) == null);
    }
    const token = try actual.renderer.acquireDeviceQuiescence();
    try t.expect(try bridge.terminal(session) == null); // Claim alone is not ack.
    try actual.adapter.closeWitnessQuiescent(token);
    const terminal = (try bridge.terminal(session)).?;
    try t.expectEqual(witness.CloseReason.host_quiescent, terminal.reason);
    try t.expect(!terminal.incomplete);
    try t.expectEqual(@as(u64, 31), terminal.observation.pending_frames);
    try actual.renderer.releaseDeviceQuiescence(token);
    try t.expectError(error.InvalidState, actual.adapter.closeWitnessQuiescent(token));
    try sameAudio(actual, plain, 31);
    try t.expectEqualDeep(terminal, (try bridge.terminal(session)).?);
    try t.expectError(error.InvalidState, bridge.requestCancel(session));
}

test "callback witness sessions reject another bridge stale generation and reconstructed same-address storage" {
    const actual = try Fixture.create();
    defer actual.destroy();
    var bridge: witness.Bridge = .{};
    var other: witness.Bridge = .{};
    const first = try attach(&actual.adapter, &bridge);
    try t.expectError(error.StaleSession, other.pop(first));
    try t.expectError(error.StaleSession, other.requestStop(first));
    var output: [2]f32 = undefined;
    try actual.adapter.renderChecked(&output, 1);
    const token = try actual.renderer.acquireDeviceQuiescence();
    try actual.adapter.closeWitnessQuiescent(token);
    try actual.adapter.detachWitnessQuiescent(token);
    try t.expectError(error.Undrained, actual.adapter.attachWitnessQuiescent(&bridge, token));
    var storage: [witness.slot_capacity]witness.Event = undefined;
    const late = try drain(&bridge, first, &storage);
    try t.expectEqual(@as(usize, 4), late.len);
    const copied = late[2];
    const second = try actual.adapter.attachWitnessQuiescent(&bridge, token);
    try t.expectEqual(first.incarnation, second.incarnation);
    try t.expectEqual(first.generation + 1, second.generation);
    try t.expectError(error.StaleSession, bridge.pop(first));
    try t.expectError(error.StaleSession, bridge.status(first));
    try t.expectError(error.StaleSession, bridge.terminal(first));
    try t.expectError(error.StaleSession, bridge.requestStop(first));
    try t.expectError(error.StaleSession, bridge.requestCancel(first));
    try t.expectEqual(first.generation, copied.generation);
    try actual.adapter.closeWitnessQuiescent(token);
    try actual.adapter.detachWitnessQuiescent(token);
    bridge = .{}; // Destruction/reconstruction only after authenticated detach.
    const reconstructed = try actual.adapter.attachWitnessQuiescent(&bridge, token);
    try t.expect(reconstructed.incarnation != first.incarnation);
    try t.expectEqual(@as(u64, 1), reconstructed.generation);
    try t.expectError(error.StaleSession, bridge.pop(first));
    try t.expectError(error.StaleSession, bridge.requestCancel(second));
    try actual.adapter.closeWitnessQuiescent(token);
    try actual.adapter.detachWitnessQuiescent(token);
    try actual.renderer.releaseDeviceQuiescence(token);
}

test "callback witness unpublished completion stays invisible and a reentrant stop waits for callback return" {
    const actual = try Fixture.create();
    defer actual.destroy();
    const plain = try Fixture.create();
    defer plain.destroy();
    var bridge: witness.Bridge = .{};
    const session = try attach(&actual.adapter, &bridge);
    defer closeAndDetach(&actual.adapter, &bridge, session);
    const Probe = struct {
        session: witness.Session,
        called: bool = false,
        failure: ?anyerror = null,
        fn hook(raw: *anyopaque, value: *witness.Bridge, event: witness.Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (event.kind != .quantum_complete or self.called) return;
            self.called = true;
            self.inspect(value, event) catch |err| {
                self.failure = err;
            };
        }
        fn inspect(self: *@This(), value: *witness.Bridge, event: witness.Event) !void {
            try t.expectEqual(@as(u64, 3), event.sequence);
            const status = try value.status(self.session);
            try t.expectEqual(@as(u64, 3), status.events_attempted);
            try t.expectEqual(@as(u64, 2), status.events_published);
            try t.expectEqual(@as(u64, 1), status.quanta_completed);
            try t.expectEqual(witness.Kind.callback_enter, (try value.pop(self.session)).?.kind);
            try t.expectEqual(witness.Kind.quantum_enter, (try value.pop(self.session)).?.kind);
            try t.expect(try value.pop(self.session) == null);
            try value.requestStop(self.session);
            try t.expect(!(try value.status(self.session)).closed);
            try t.expect(try value.terminal(self.session) == null);
        }
    };
    var probe: Probe = .{ .session = session };
    bridge.test_before_publish_hook = .{ .context = &probe, .call = Probe.hook };
    defer bridge.test_before_publish_hook = null;
    try sameAudio(actual, plain, 97); // A stop cannot truncate its four quanta.
    try t.expect(probe.called);
    if (probe.failure) |err| return err;
    const terminal = (try bridge.terminal(session)).?;
    try t.expect(!terminal.incomplete);
    try t.expectEqual(witness.CloseReason.producer_boundary, terminal.reason);
    try t.expectEqual(@as(u64, 4), terminal.quanta_completed);
    try t.expectEqual(@as(u64, 10), terminal.events_attempted);
    var storage: [witness.slot_capacity]witness.Event = undefined;
    const late = try drain(&bridge, session, &storage);
    try t.expectEqual(@as(usize, 8), late.len);
    try t.expectEqual(@as(u64, 3), late[0].sequence);
    try t.expectEqual(witness.Kind.quantum_complete, late[0].kind);
    try t.expectEqual(witness.Kind.callback_complete, late[late.len - 1].kind);
}

test "callback witness cancellation inside the real scheduler span cannot acknowledge before Render returns" {
    const actual = try Fixture.create();
    defer actual.destroy();
    const plain = try Fixture.create();
    defer plain.destroy();
    var bridge: witness.Bridge = .{};
    const session = try attach(&actual.adapter, &bridge);
    defer closeAndDetach(&actual.adapter, &bridge, session);
    const Probe = struct {
        bridge: *witness.Bridge,
        session: witness.Session,
        renderer: *runtime.RuntimeRenderer,
        called: bool = false,
        failure: ?anyerror = null,
        fn hook(raw: *anyopaque, stage: runtime.scheduler.GateStage) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (stage != .before_span or self.called) return;
            self.called = true;
            self.inspect() catch |err| {
                self.failure = err;
            };
        }
        fn inspect(self: *@This()) !void {
            try t.expectEqual(@as(u64, 1), self.renderer.callObservation().sequence & 1);
            try t.expectError(error.DrainPending, self.renderer.acquireDeviceQuiescence());
            try self.bridge.requestCancel(self.session);
            try t.expect(try self.bridge.terminal(self.session) == null);
            const status = try self.bridge.status(self.session);
            try t.expect(!status.closed);
            try t.expectEqual(@as(u64, 1), status.quanta_entered);
            try t.expectEqual(@as(u64, 0), status.quanta_completed);
        }
    };
    var probe: Probe = .{ .bridge = &bridge, .session = session, .renderer = actual.renderer };
    actual.control.scheduled.test_hook = .{ .context = &probe, .call = Probe.hook };
    defer actual.control.scheduled.test_hook = null;
    try sameAudio(actual, plain, 65);
    try t.expect(probe.called);
    if (probe.failure) |err| return err;
    const terminal = (try bridge.terminal(session)).?;
    try t.expect(terminal.incomplete);
    try t.expectEqual(witness.Failure.cancelled, terminal.failure);
    try t.expectEqual(witness.CloseReason.cancelled, terminal.reason);
    try t.expectEqual(@as(u64, 3), terminal.quanta_entered);
    try t.expectEqual(terminal.quanta_entered, terminal.quanta_completed);
    try t.expectEqual(terminal.callbacks_entered, terminal.callbacks_completed);
    try sameAudio(actual, plain, 65);
    try t.expectEqualDeep(terminal, (try bridge.terminal(session)).?);
}

const stream = @import("public_stream_replay_fixture.zig");
fn startStream(files: *stream.Files) !void {
    _ = try files.run.owner.start(files.run.bank.?, stream.authored.state_source);
    for (0..16) |_| {
        try files.workerDrain();
        try files.run.pump();
        a.free(try files.run.render(256));
        try files.run.pump();
        if ((try files.run.owner.snapshotV1()).state == .playing and files.run.owner.pending == null) {
            try t.expectEqual(@as(usize, 4), files.run.renderer.activeVoiceCount());
            return;
        }
    }
    return error.StreamDidNotStart;
}

test "callback witness overflow leaves actual file-backed Opus adapter playback and Worker ownership unchanged" {
    const bytes = try stream.build();
    defer a.free(bytes);
    const actual = try stream.Files.create(bytes, stream.default_config);
    defer actual.finish() catch unreachable;
    const plain = try stream.Files.create(bytes, stream.default_config);
    defer plain.finish() catch unreachable;
    try startStream(actual);
    try startStream(plain);
    var bridge: witness.Bridge = .{};
    const session = try attach(&actual.run.backend.adapter, &bridge);
    defer closeAndDetach(&actual.run.backend.adapter, &bridge, session);
    const before = actual.run.renderer.renderFrame();
    var audible = false;
    for (0..40) |index| {
        try actual.workerDrain();
        try plain.workerDrain();
        try actual.run.pump();
        try plain.run.pump();
        const reads = actual.reads;
        const frames: u32 = switch (index) {
            0 => 1,
            1 => 17,
            2 => 1025,
            else => 256,
        };
        const expected = try plain.run.render(frames);
        defer a.free(expected);
        const output = try actual.run.render(frames);
        defer a.free(output);
        try t.expectEqualSlices(f32, expected, output);
        try t.expectEqual(reads, actual.reads); // Provider I/O stays on Worker.
        try t.expect(!actual.wrong_owner);
        try t.expectEqualDeep(plain.run.backend.adapter.accounting(), actual.run.backend.adapter.accounting());
        try t.expectEqual(plain.run.renderer.renderFrame(), actual.run.renderer.renderFrame());
        audible = audible or stream.authored.peak(output) > 0.001;
        try actual.run.pump();
        try plain.run.pump();
    }
    try t.expect(audible);
    try t.expect(actual.run.renderer.renderFrame() > before + 8192);
    try t.expectEqual(@as(u64, 0), (try actual.run.owner.snapshotV1()).stream_fault_count);
    try t.expectEqual(witness.Failure.queue_full, (try bridge.status(session)).failure);
    const token = try actual.run.renderer.acquireDeviceQuiescence();
    try actual.run.backend.adapter.closeWitnessQuiescent(token);
    try actual.run.renderer.releaseDeviceQuiescence(token);
    const terminal = (try bridge.terminal(session)).?;
    try t.expect(terminal.incomplete);
    try t.expectEqual(witness.Failure.queue_full, terminal.failure);
    // This is file-backed streaming through the production adapter, not a
    // physical-device streaming qualification or a replay completeness proof.
}

test "callback witness shutdown drain cannot certify an unwitnessed real Render frontier as lossless" {
    const actual = try Fixture.create();
    defer actual.destroy();
    var bridge: witness.Bridge = .{};
    const session = try attach(&actual.adapter, &bridge);
    defer closeAndDetach(&actual.adapter, &bridge, session);
    var output: [64]f32 = undefined;
    try actual.adapter.renderChecked(&output, 32);
    const observed_frame = actual.renderer.renderFrame();
    const observed_call = actual.renderer.callObservation().sequence;
    try bridge.requestStop(session);
    try t.expect(try bridge.terminal(session) == null);
    try actual.control.submitShutdown();
    _ = try actual.control.controlTick(runtime.max_control_drain);
    const token = try actual.renderer.acquireDeviceQuiescence();
    defer actual.renderer.releaseDeviceQuiescence(token) catch unreachable;
    // The real host teardown path invokes the same RuntimeRenderer while no
    // driver callback is left to publish quantum metadata or acknowledge stop.
    try actual.adapter.drainShutdownQuiescent(token);
    try t.expectEqual(observed_frame + 32, actual.renderer.renderFrame());
    try t.expectEqual(observed_call + 2, actual.renderer.callObservation().sequence);
    try t.expectEqual(@as(u64, 32), actual.adapter.accounting().flushed_frames);
    try t.expect(try bridge.terminal(session) == null);
    try actual.adapter.closeWitnessQuiescent(token);
    const terminal = (try bridge.terminal(session)).?;
    try t.expectEqual(@as(u64, 1), terminal.quanta_completed);
    try t.expectEqual(observed_frame + 32, terminal.observation.render_frame);
    try t.expectEqual(observed_call + 2, terminal.observation.render_call_sequence);
    try t.expect(terminal.incomplete);
    try t.expect(terminal.failure != .none);
}

test "callback witness authentic nonzero attach frontier closes cleanly without inventing prior events" {
    const actual = try Fixture.create();
    defer actual.destroy();
    const plain = try Fixture.create();
    defer plain.destroy();
    const frame = actual.renderer.renderFrame();
    const call = actual.renderer.callObservation().sequence;
    try t.expect(frame > 0 and call > 0);
    var bridge: witness.Bridge = .{};
    const session = try attach(&actual.adapter, &bridge);
    defer closeAndDetach(&actual.adapter, &bridge, session);
    const token = try actual.renderer.acquireDeviceQuiescence();
    try actual.adapter.closeWitnessQuiescent(token);
    try actual.renderer.releaseDeviceQuiescence(token);
    const terminal = (try bridge.terminal(session)).?;
    try t.expect(!terminal.incomplete);
    try t.expectEqual(witness.Failure.none, terminal.failure);
    try t.expectEqual(@as(u64, 0), terminal.events_attempted);
    try t.expectEqual(@as(u64, 0), terminal.quanta_completed);
    try t.expectEqual(frame, terminal.observation.render_frame);
    try t.expectEqual(call, terminal.observation.render_call_sequence);
    try sameAudio(actual, plain, 97);
    try t.expect(actual.renderer.renderFrame() > frame);
    try t.expectEqualDeep(terminal, (try bridge.terminal(session)).?);
    try t.expect(try bridge.pop(session) == null);
}

test "callback witness detects real bypass Render before first callback and between observed callbacks" {
    for ([_]bool{ false, true }) |between_callbacks| {
        const actual = try Fixture.create();
        defer actual.destroy();
        var bridge: witness.Bridge = .{};
        const session = try attach(&actual.adapter, &bridge);
        defer closeAndDetach(&actual.adapter, &bridge, session);
        var output: [64]f32 = undefined;
        if (between_callbacks) try actual.adapter.renderChecked(&output, 32);
        const before = actual.renderer.renderFrame();
        const call = actual.renderer.callObservation().sequence;
        // A real extra invocation of the one production renderer. No witness
        // Observation, counter, queue cell or generation is assigned by tests.
        actual.renderer.render(&output, 32, 2);
        try t.expectEqual(before + 32, actual.renderer.renderFrame());
        try t.expectEqual(call + 2, actual.renderer.callObservation().sequence);
        if (between_callbacks) {
            try actual.adapter.renderChecked(output[0..2], 1);
            try t.expectEqual(witness.Failure.unobserved_render, (try bridge.status(session)).failure);
        }
        const token = try actual.renderer.acquireDeviceQuiescence();
        try actual.adapter.closeWitnessQuiescent(token);
        try actual.renderer.releaseDeviceQuiescence(token);
        const terminal = (try bridge.terminal(session)).?;
        try t.expect(terminal.incomplete);
        try t.expectEqual(witness.Failure.unobserved_render, terminal.failure);
        try t.expectEqual(if (between_callbacks) @as(u64, 2) else 0, terminal.quanta_completed);
        try t.expectEqual(if (between_callbacks) @as(u64, 8) else 0, terminal.events_published);
        try t.expectEqual(actual.renderer.renderFrame(), terminal.observation.render_frame);
        try t.expectEqual(actual.renderer.callObservation().sequence, terminal.observation.render_call_sequence);
    }
}

fn expectInitialAdapter(adapter: *audio.device.RuntimeFixedQuantumAdapter, renderer: *runtime.RuntimeRenderer, quantum: u32) !void {
    const frame = renderer.renderFrame();
    try t.expect(adapter.renderer == renderer);
    try t.expectEqual(quantum, adapter.quantum_frames);
    try t.expectEqual(@as(u16, 2), adapter.channels);
    try t.expectEqual(frame, adapter.origin_render_frame);
    try t.expectEqual(@as(usize, 0), adapter.pending_start);
    try t.expectEqual(@as(usize, 0), adapter.pending_len);
    try t.expectEqual(@as(u64, 1), adapter.pending_epoch);
    try t.expectEqual(@as(u64, 1), adapter.device_epoch);
    try t.expect(adapter.last_flush == null);
    try t.expect(adapter.witness == null and !adapter.witness_callback_active);
    var expected: audio.device.RuntimeAccounting = .{
        .generated_frames = 0,
        .submitted_frames = 0,
        .pending_frames = 0,
        .flushed_frames = 0,
        .device_epoch = 1,
        .epoch_submitted_frames = 0,
        .pending_start_frame = frame,
        .pending_end_frame = frame,
        .delivery = .unavailable,
    };
    try t.expectEqualDeep(expected, adapter.accounting());
    expected.observation_sequence = 2; // Exactly the initial full publication.
    try t.expectEqualDeep(expected, adapter.tryAccounting().?);
}

test "runtime adapter in-place construction matches legacy production PCM and accounting" {
    for ([_]u32{ 1, 32, 1024 }) |quantum| {
        const actual = try Fixture.create();
        defer actual.destroy();
        const plain = try Fixture.create();
        defer plain.destroy();
        // Both real renderers are already at a nonzero startup frontier, with
        // no pending FIFO data and no attached callback or witness lifetime.
        try actual.adapter.initInPlace(actual.renderer, quantum, 2);
        plain.adapter = try audio.device.RuntimeFixedQuantumAdapter.init(plain.renderer, quantum, 2);
        try expectInitialAdapter(&actual.adapter, actual.renderer, quantum);
        try expectInitialAdapter(&plain.adapter, plain.renderer, quantum);
        var marker: [2]f32 = undefined;
        var baseline_marker: [2]f32 = undefined;
        try actual.adapter.renderChecked(&marker, 1);
        try plain.adapter.renderChecked(&baseline_marker, 1);
        try t.expectEqualSlices(f32, actual.samples[64..66], &marker);
        try t.expectEqualSlices(f32, &baseline_marker, &marker);
        for ([_]u32{ 1, 7, 32, 257, 1025 }) |frames| {
            try sameAudio(actual, plain, frames);
            try t.expectEqualDeep(plain.adapter.tryAccounting().?, actual.adapter.tryAccounting().?);
        }
    }
}

test "runtime offline backend in-place construction matches legacy production FIFO behavior" {
    const actual = try Fixture.create();
    defer actual.destroy();
    const plain = try Fixture.create();
    defer plain.destroy();
    const in_place = try a.create(audio.RuntimeOfflineBackend);
    defer a.destroy(in_place);
    const legacy = try a.create(audio.RuntimeOfflineBackend);
    defer a.destroy(legacy);
    try in_place.initInPlace(actual.renderer, 32, 2);
    legacy.* = try audio.RuntimeOfflineBackend.init(plain.renderer, 32, 2);
    try t.expect(in_place.renderer == actual.renderer);
    try t.expect(!in_place.lost and !in_place.loss_queued and in_place.loss == null);
    try t.expect(!in_place.loss_signal.pending.load(.acquire));
    try expectInitialAdapter(&in_place.adapter, actual.renderer, 32);
    try expectInitialAdapter(&legacy.adapter, plain.renderer, 32);
    const marker = try in_place.renderFrames(a, 1);
    defer a.free(marker);
    const baseline_marker = try legacy.renderFrames(a, 1);
    defer a.free(baseline_marker);
    try t.expectEqualSlices(f32, actual.samples[64..66], marker);
    try t.expectEqualSlices(f32, baseline_marker, marker);
    for ([_]u32{ 1, 7, 65, 1025 }) |frames| {
        const expected = try legacy.renderFrames(a, frames);
        defer a.free(expected);
        const output = try in_place.renderFrames(a, frames);
        defer a.free(output);
        try t.expectEqualSlices(f32, expected, output);
        try t.expectEqualDeep(legacy.adapter.accounting(), in_place.adapter.accounting());
        try t.expectEqualDeep(legacy.adapter.tryAccounting().?, in_place.adapter.tryAccounting().?);
        try t.expectEqual(plain.renderer.renderFrame(), actual.renderer.renderFrame());
        try t.expectEqualDeep(plain.renderer.callObservation(), actual.renderer.callObservation());
    }
    _ = try in_place.adapter.changeEpoch(2);
    _ = try legacy.adapter.changeEpoch(2);
    try t.expectEqualDeep(legacy.adapter.accounting(), in_place.adapter.accounting());
}

fn rejectInitializationWithoutMutation(destination: anytype, renderer: *runtime.RuntimeRenderer) !void {
    // Snapshot an already valid object with genuine partial callback state.
    // This is a byte comparison only; no counter or PCM outcome is fabricated.
    const before = try a.dupe(u8, std.mem.asBytes(destination));
    defer a.free(before);
    const frame = renderer.renderFrame();
    const call = renderer.callObservation();
    for ([_]struct { quantum: u32, channels: u16, failure: anyerror }{
        .{ .quantum = 0, .channels = 2, .failure = error.InvalidArgument },
        .{ .quantum = 1025, .channels = 2, .failure = error.InvalidArgument },
        .{ .quantum = 32, .channels = 0, .failure = error.UnsupportedChannelLayout },
        .{ .quantum = 32, .channels = 6, .failure = error.UnsupportedChannelLayout },
    }) |invalid| {
        try t.expectError(invalid.failure, destination.initInPlace(renderer, invalid.quantum, invalid.channels));
        try t.expectEqualSlices(u8, before, std.mem.asBytes(destination));
        try t.expectError(invalid.failure, audio.device.RuntimeFixedQuantumAdapter.validateConfig(renderer, invalid.quantum, invalid.channels));
        try t.expectEqualSlices(u8, before, std.mem.asBytes(destination));
        try t.expectEqual(frame, renderer.renderFrame());
        try t.expectEqualDeep(call, renderer.callObservation());
    }
}

test "runtime in-place adapter and backend reject bad configuration before changing destination" {
    const actual = try Fixture.create();
    defer actual.destroy();
    const adapter = try a.create(audio.device.RuntimeFixedQuantumAdapter);
    defer a.destroy(adapter);
    // Define unused pending storage/padding before the byte preservation check.
    @memset(std.mem.asBytes(adapter), 0xa5);
    try adapter.initInPlace(actual.renderer, 32, 2);
    var first: [2]f32 = undefined;
    try adapter.renderChecked(&first, 1);
    try t.expectEqual(@as(u64, 31), adapter.accounting().pending_frames);
    try rejectInitializationWithoutMutation(adapter, actual.renderer);
    _ = try adapter.changeEpoch(2);

    const backend = try a.create(audio.RuntimeOfflineBackend);
    defer a.destroy(backend);
    @memset(std.mem.asBytes(backend), 0xa5);
    try backend.initInPlace(actual.renderer, 32, 2);
    const output = try backend.renderFrames(a, 1);
    defer a.free(output);
    try t.expectEqual(@as(u64, 31), backend.adapter.accounting().pending_frames);
    try t.expect(backend.signalLost()); // Non-default actual notification cell.
    try rejectInitializationWithoutMutation(backend, actual.renderer);
    try t.expect(backend.loss_signal.pending.load(.acquire));
    _ = try backend.adapter.changeEpoch(2);
}

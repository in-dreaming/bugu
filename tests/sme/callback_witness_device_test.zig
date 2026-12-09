//! Author tests using miniaudio's real software-only null backend thread.
//! They establish callback entry, metadata closure and joined lifetime, not
//! physical-device delivery, hardware qualification or streamed replay support.
const std = @import("std");
const audio = @import("bugu_audio");
const witness = @import("sme-render-witness");
const runtime = audio.runtime;
const t = std.testing;
const a = t.allocator;
const source = [_]f32{0.125} ** 1024;
const config: audio.DeviceConfig = .{ .channels = 2, .period_frames = 256, .backend = .null_backend };

const Fixture = struct {
    control: *runtime.ControlRuntime,
    renderer: *runtime.RuntimeRenderer,
    backend: *audio.RuntimeMiniaudioBackend,
    owner: runtime.SampleOwner,

    fn create() !*Fixture {
        const self = try createUnopened();
        errdefer self.destroy();
        try self.backend.open(config);
        return self;
    }

    fn createUnopened() !*Fixture {
        const self = try a.create(Fixture);
        errdefer a.destroy(self);
        self.control = try runtime.ControlRuntime.create(a);
        errdefer a.destroy(self.control);
        self.renderer = try a.create(runtime.RuntimeRenderer);
        errdefer a.destroy(self.renderer);
        self.renderer.initInPlace(self.control, 48_000);
        self.owner = try runtime.SampleOwner.init(&source);
        const instance = try self.control.reserveInstance();
        try self.control.submitPlay(.{ .instance = instance, .owner = &self.owner, .params = .{ .loop = true, .bus = .sfx, .gain = 1, .lowpass_hz = 24000, .pan = -1 } });
        _ = try self.control.controlTick(runtime.max_control_drain);
        self.backend = try a.create(audio.RuntimeMiniaudioBackend);
        errdefer a.destroy(self.backend);
        self.backend.* = try audio.RuntimeMiniaudioBackend.init(self.renderer, 256, 2);
        return self;
    }

    fn destroy(self: *Fixture) void {
        self.backend.deinit();
        self.control.submitShutdown() catch unreachable;
        _ = self.control.controlTick(runtime.max_control_drain) catch unreachable;
        var tail: [512]f32 = undefined;
        self.renderer.render(&tail, 256, 2);
        _ = self.control.controlTick(runtime.max_control_drain) catch unreachable;
        self.owner.retire();
        self.control.destroy() catch unreachable;
        t.expect(self.owner.canDestroy()) catch unreachable;
        a.destroy(self.backend);
        a.destroy(self.renderer);
        a.destroy(self.control);
        a.destroy(self);
    }
};

fn attach(backend: *audio.RuntimeMiniaudioBackend, bridge: *witness.Bridge) !witness.Session {
    const token = try backend.renderer.acquireDeviceQuiescence();
    defer backend.renderer.releaseDeviceQuiescence(token) catch unreachable;
    return backend.adapter.attachWitnessQuiescent(bridge, token);
}

fn stopAndDetach(backend: *audio.RuntimeMiniaudioBackend, bridge: *witness.Bridge, session: witness.Session) void {
    backend.stop();
    const token = backend.renderer.acquireDeviceQuiescence() catch unreachable;
    defer backend.renderer.releaseDeviceQuiescence(token) catch unreachable;
    backend.adapter.closeWitnessQuiescent(token) catch unreachable;
    while ((bridge.pop(session) catch unreachable) != null) {}
    backend.adapter.detachWitnessQuiescent(token) catch unreachable;
}

const ThreadProbe = struct {
    thread: std.atomic.Value(std.Thread.Id) = .init(0),
    fn hook(raw: *anyopaque, _: *witness.Bridge, event: witness.Event) void {
        if (event.kind != .callback_enter) return;
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.thread.store(std.Thread.getCurrentId(), .release);
    }
};

const Collector = struct {
    events: u64 = 0,
    callbacks: u64 = 0,
    quanta: u64 = 0,
    quantum_enter: ?witness.Event = null,
    fn collect(self: *Collector, bridge: *witness.Bridge, session: witness.Session) !void {
        while (try bridge.pop(session)) |event| {
            self.events += 1;
            try t.expectEqual(self.events, event.sequence);
            try t.expectEqual(session.incarnation, event.incarnation);
            try t.expectEqual(session.generation, event.generation);
            try t.expectEqual(witness.Source.device_callback, event.source);
            switch (event.kind) {
                .callback_enter => {},
                .callback_complete => {
                    self.callbacks += 1;
                    const accounting = event.observation;
                    try t.expectEqual(accounting.generated_frames, accounting.submitted_frames + accounting.pending_frames + accounting.flushed_frames);
                    try t.expectEqual(.unavailable, accounting.delivery.quality);
                },
                .quantum_enter => {
                    try t.expect(self.quantum_enter == null);
                    self.quantum_enter = event;
                },
                .quantum_complete => {
                    const entered = self.quantum_enter orelse return error.MissingQuantumEntry;
                    try t.expectEqual(entered.quantum_index, event.quantum_index);
                    try t.expectEqual(entered.callback_index, event.callback_index);
                    try t.expectEqual(entered.observation.render_frame + 256, event.observation.render_frame);
                    try t.expectEqual(entered.observation.render_call_sequence + 2, event.observation.render_call_sequence);
                    self.quanta += 1;
                    self.quantum_enter = null;
                },
            }
        }
    }
};

fn waitForCallback(backend: *audio.RuntimeMiniaudioBackend, before: u64) !void {
    for (0..1000) |_| {
        if (backend.renderer.telemetry.snapshot().callback_count > before) return;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    return error.NoRealNullBackendCallback;
}

test "software null backend witnesses real worker entry and explicit joined quiescent closure" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    var bridge: witness.Bridge = .{};
    const session = try attach(fixture.backend, &bridge);
    defer stopAndDetach(fixture.backend, &bridge, session);
    var thread: ThreadProbe = .{};
    bridge.test_before_publish_hook = .{ .context = &thread, .call = ThreadProbe.hook };
    const caller = std.Thread.getCurrentId();
    try fixture.backend.start();
    var collector: Collector = .{};
    for (0..1000) |_| {
        try collector.collect(&bridge, session);
        if (collector.callbacks >= 2 and thread.thread.load(.acquire) != 0) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    try t.expect(collector.callbacks >= 2);
    try t.expect(thread.thread.load(.acquire) != caller);
    try t.expectError(error.DrainPending, fixture.renderer.acquireDeviceQuiescence());
    try t.expect(try bridge.terminal(session) == null);
    fixture.backend.stop(); // Real ma_device_uninit joins the software worker.
    bridge.test_before_publish_hook = null;
    try t.expect(!fixture.backend.context_initialized);
    try t.expect(!fixture.backend.callback_registered);
    try t.expect(!fixture.renderer.device_callbacks_active.load(.acquire));
    const stopped = fixture.renderer.telemetry.snapshot().callback_count;
    try std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake);
    try t.expectEqual(stopped, fixture.renderer.telemetry.snapshot().callback_count);
    try collector.collect(&bridge, session);
    try bridge.requestStop(session); // No callback remains to acknowledge it.
    try t.expect(try bridge.terminal(session) == null);
    const token = try fixture.renderer.acquireDeviceQuiescence();
    try t.expect(try bridge.terminal(session) == null);
    try fixture.backend.adapter.closeWitnessQuiescent(token);
    try fixture.renderer.releaseDeviceQuiescence(token);
    const terminal = (try bridge.terminal(session)).?;
    try t.expectEqual(witness.CloseReason.host_quiescent, terminal.reason);
    try t.expect(!terminal.incomplete);
    try t.expectEqual(witness.Failure.none, terminal.failure);
    try t.expectEqual(collector.callbacks, terminal.callbacks_completed);
    try t.expectEqual(collector.quanta, terminal.quanta_completed);
    try t.expectEqual(collector.events, terminal.events_published);
    try t.expect(collector.quanta > 0);
    try t.expectEqual(terminal.callbacks_entered, terminal.callbacks_completed);
    try t.expectEqual(terminal.quanta_entered, terminal.quanta_completed);
}

test "software null backend full queue cannot hide boundary stop and audio continues beyond evidence closure" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    var bridge: witness.Bridge = .{};
    const session = try attach(fixture.backend, &bridge);
    defer stopAndDetach(fixture.backend, &bridge, session);
    try fixture.backend.start();
    for (0..1000) |_| {
        if ((try bridge.status(session)).failure == .queue_full) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    const saturated = try bridge.status(session);
    try t.expectEqual(witness.Failure.queue_full, saturated.failure);
    try t.expectEqual(@as(u64, witness.slot_capacity), saturated.events_published);
    try t.expectEqual(@as(u64, 0), saturated.events_consumed);
    try bridge.requestStop(session);
    var closed: ?witness.Terminal = null;
    for (0..1000) |_| {
        closed = try bridge.terminal(session);
        if (closed != null) break;
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    }
    const terminal = closed orelse return error.StopNotAcknowledged;
    try t.expect(terminal.incomplete);
    try t.expectEqual(witness.Failure.queue_full, terminal.failure);
    try t.expectEqual(witness.CloseReason.producer_boundary, terminal.reason);
    try t.expect(terminal.dropped_events > 0);
    try t.expectEqual(terminal.callbacks_entered, terminal.callbacks_completed);
    const closed_callbacks = fixture.renderer.telemetry.snapshot().callback_count;
    try waitForCallback(fixture.backend, closed_callbacks);
    try t.expectEqual(.running, fixture.backend.state);
    try t.expect(fixture.renderer.renderFrame() > terminal.observation.render_frame);
    try t.expectEqualDeep(terminal, (try bridge.terminal(session)).?);
    // A closed metadata interval is not permission to detach/free its pointer.
    try t.expectError(error.DrainPending, fixture.renderer.acquireDeviceQuiescence());
    fixture.backend.stop();
    try t.expect(fixture.renderer.activeVoiceCount() > 0); // Music/SFX not stopped.
    const accounting = fixture.backend.adapter.accounting();
    try t.expectEqual(accounting.generated_frames, accounting.submitted_frames + accounting.pending_frames + accounting.flushed_frames);
    var count: usize = 0;
    while (try bridge.pop(session)) |event| {
        count += 1;
        try t.expectEqual(@as(u64, count), event.sequence);
        try t.expectEqual(witness.Source.device_callback, event.source);
    }
    try t.expectEqual(witness.slot_capacity, count);
    try t.expectEqualDeep(terminal, (try bridge.terminal(session)).?);
}

const stream = @import("public_stream_replay_fixture.zig");
const music = stream.music;
test "software null callback witness never widens existing serial recording profiles two three or four" {
    const bytes = try stream.build();
    defer a.free(bytes);
    for ([_]music.PublicReplayV1.Profile{ .stream_serial_v1, .stream_direct_state_serial_v1, .stream_fill_state_serial_v1 }) |profile| {
        var runtime_config = stream.default_config;
        runtime_config.snapshot_profile = switch (profile) {
            .stream_serial_v1 => .resident_v1,
            .stream_direct_state_serial_v1 => .stream_direct_v1,
            .stream_fill_state_serial_v1 => .stream_fill_v1,
            else => unreachable,
        };
        const files = try stream.Files.create(bytes, runtime_config);
        defer files.finish() catch unreachable;
        const backend = try a.create(audio.RuntimeMiniaudioBackend);
        defer a.destroy(backend);
        backend.* = try audio.RuntimeMiniaudioBackend.init(files.run.renderer, 256, 2);
        defer backend.deinit();
        try backend.open(config);
        var bridge: witness.Bridge = .{};
        const session = try attach(backend, &bridge);
        defer stopAndDetach(backend, &bridge, session);
        const storage = try a.create(music.ChunkRecordingV1.Storage);
        defer a.destroy(storage);
        storage.* = .{};
        const before = files.run.renderer.telemetry.snapshot().callback_count;
        try backend.start();
        try waitForCallback(backend, before);
        try t.expect(files.run.renderer.device_callbacks_active.load(.acquire));
        const result = files.run.owner.beginChunkRecordingV1(storage, .{
            .profile = profile,
            .recording_nonce = [_]u8{0x5a} ** 32,
            .storage_id = 741,
            .incarnation = 1,
            .max_inputs = 4096,
        });
        switch (result) {
            .not_started => |err| try t.expectEqual(error.UnsupportedCapability, err),
            .started => return error.LiveCallbackRecordingUnexpectedlyStarted,
        }
        if (profile != .stream_fill_state_serial_v1) try t.expectError(error.UnsupportedCapability, files.run.owner.beginRecordingV1(profile));
        try t.expectEqual(.retained, files.run.owner.public_recording.mode);
        try t.expectEqual(.disabled, files.run.owner.public_recording.phase);
        try t.expect(files.run.owner.public_recording.chunk_storage == null);
        try t.expectEqual(@as(usize, 0), files.run.owner.replayInputs().len);
        try t.expectEqual(@as(usize, 0), files.run.owner.scheduleRecords().len);
        try t.expect(!files.run.owner.recordingHeader().complete);
        // Loaded real Opus assets establish profile compatibility. This fixture
        // does not play a stream on the device, and makes no such qualification.
    }
}

// The new private Host consumes these same fixed facts. These tests only prove
// reached native sites and passive output preservation; they grant no replay
// admission and do not treat early-zero branches as successful PCM evidence.
const EntryFacts = struct {
    const Backend = audio.RuntimeMiniaudioBackend;
    const Admission = runtime.RuntimeRenderer.TestRenderAdmission;
    const Item = struct { outer: u64, value: Backend.TestCallbackEvent };
    const Subcall = struct { outer: u64, ordinal: u32, value: Admission };
    items: [4096]Item = undefined,
    subcalls: [4096]Subcall = undefined,
    count: usize = 0,
    subcall_count: usize = 0,
    outer: u64 = 0,
    active: bool = false,
    ordinal: u32 = 0,
    bad: bool = false,
    thread: ?std.Thread.Id = null,
    fn event(raw: *anyopaque, value: Backend.TestCallbackEvent) void {
        const self: *EntryFacts = @ptrCast(@alignCast(raw));
        if (value == .enter) {
            if (self.active) self.bad = true;
            self.outer += 1;
            self.ordinal = 0;
            self.active = true;
            self.thread = std.Thread.getCurrentId();
        } else if (!self.active) self.bad = true;
        if (self.count == self.items.len) {
            self.bad = true;
        } else {
            self.items[self.count] = .{ .outer = self.outer, .value = value };
            self.count += 1;
        }
        if (value == .returned) self.active = false;
    }
    fn admission(raw: *anyopaque, value: Admission) void {
        const self: *EntryFacts = @ptrCast(@alignCast(raw));
        if (!self.active) self.bad = true;
        self.ordinal += 1;
        if (self.subcall_count == self.subcalls.len) {
            self.bad = true;
            return;
        }
        self.subcalls[self.subcall_count] = .{ .outer = self.outer, .ordinal = self.ordinal, .value = value };
        self.subcall_count += 1;
    }
    fn attach(self: *EntryFacts, fixture: *Fixture) void {
        fixture.backend.test_callback_facts = .{ .context = self, .call = event };
        fixture.renderer.test_render_admission_hook = .{ .context = self, .call = admission };
    }
    fn stopAndClear(_: *EntryFacts, fixture: *Fixture) void {
        fixture.backend.stop(); // Actual callback join before plain probe reads.
        fixture.backend.test_callback_facts = null;
        fixture.renderer.test_render_admission_hook = null;
    }
};

test "passive callback facts preserve actual multi-quantum output and reached early-return prefixes" {
    const ordinary = try Fixture.create();
    defer ordinary.destroy();
    const observed = try Fixture.create();
    defer observed.destroy();
    const probe = try a.create(EntryFacts);
    defer a.destroy(probe);
    probe.* = .{};
    probe.attach(observed);
    defer probe.stopAndClear(observed);
    var plain: [1097 * 2]f32 = undefined;
    var captured: [1097 * 2]f32 = undefined;
    try audio.RuntimeMiniaudioBackend.DriverTest.callbackUnstarted(ordinary.backend, &plain, 1097);
    try audio.RuntimeMiniaudioBackend.DriverTest.callbackUnstarted(observed.backend, &captured, 1097);
    try t.expectEqualSlices(u8, std.mem.sliceAsBytes(&plain), std.mem.sliceAsBytes(&captured));
    try t.expectEqual(ordinary.backend.adapter.pending_len, observed.backend.adapter.pending_len);
    try t.expectEqual(ordinary.backend.adapter.submitted_frames, observed.backend.adapter.submitted_frames);
    try t.expectEqual(@as(usize, 3), probe.count);
    try t.expectEqual(@as(u32, 1097), probe.items[0].value.enter.frame_count);
    try t.expectEqual(@as(u16, 2), probe.items[0].value.enter.channels);
    try t.expect(probe.items[0].value.enter.output_present and !probe.items[1].value.loss_acquired);
    try t.expectEqual(.completed, probe.items[2].value.returned.kind);
    try t.expect(probe.items[2].value.returned.failure == null);
    try t.expectEqual(@as(usize, 5), probe.subcall_count);
    for (probe.subcalls[0..probe.subcall_count], 0..) |subcall, index| {
        try t.expectEqual(@as(u64, 1), subcall.outer);
        try t.expectEqual(@as(u32, @intCast(index + 1)), subcall.ordinal);
        try t.expect(subcall.value.adapter and subcall.value.cas_observed == null);
        try t.expectEqual(@as(u32, 256), subcall.value.frame_count);
        try t.expectEqual(@as(u16, 2), subcall.value.channels);
    }
    // No output returns before the original loss acquire and before any CAS.
    try audio.RuntimeMiniaudioBackend.DriverTest.callbackUnstarted(observed.backend, null, 7);
    try t.expectEqual(@as(usize, 5), probe.count);
    try t.expect(!probe.items[3].value.enter.output_present);
    try t.expectEqual(.no_output, probe.items[4].value.returned.kind);
    try t.expect(probe.items[4].value.returned.failure == null);
    try t.expectEqual(@as(usize, 5), probe.subcall_count);
    // Real signal publication, not a forged loss bit. The callback consumes its
    // original acquire once and returns zero output without renderer admission.
    try t.expect(observed.backend.signalLost());
    var loss: [14]f32 = @splat(1);
    try audio.RuntimeMiniaudioBackend.DriverTest.callbackUnstarted(observed.backend, &loss, 7);
    try t.expectEqual(@as(usize, 8), probe.count);
    try t.expect(probe.items[6].value.loss_acquired);
    try t.expectEqual(.loss_zero, probe.items[7].value.returned.kind);
    for (loss) |sample| try t.expectEqual(@as(f32, 0), sample);
    try t.expectEqual(@as(usize, 5), probe.subcall_count);
    try t.expect(!probe.bad and !probe.active);
}

test "passive callback facts use the actual null-device thread and retain storage through join" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const probe = try a.create(EntryFacts);
    defer a.destroy(probe);
    probe.* = .{};
    probe.attach(fixture);
    defer probe.stopAndClear(fixture);
    const caller = std.Thread.getCurrentId();
    const before = fixture.renderer.telemetry.snapshot().callback_count;
    try fixture.backend.start();
    try waitForCallback(fixture.backend, before);
    fixture.backend.stop();
    try t.expect(probe.thread != null and probe.thread.? != caller);
    try t.expect(!probe.bad and !probe.active and probe.outer > 0 and probe.subcall_count > 0);
    try t.expectEqual(probe.outer * 3, probe.count);
    for (probe.items[0..probe.count]) |item| switch (item.value) {
        .enter => |value| try t.expect(value.output_present),
        .loss_acquired => |value| try t.expect(!value),
        .returned => |value| try t.expect(value.kind == .completed and value.failure == null),
    };
}

const AdmissionFacts = struct {
    values: [4]runtime.RuntimeRenderer.TestRenderAdmission = undefined,
    count: usize = 0,
    fn call(raw: *anyopaque, value: runtime.RuntimeRenderer.TestRenderAdmission) void {
        const self: *AdmissionFacts = @ptrCast(@alignCast(raw));
        if (self.count < self.values.len) self.values[self.count] = value;
        self.count += 1;
    }
};
test "Render admission facts retain the original rejected CAS without advancing actual call sequence" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    var facts: AdmissionFacts = .{};
    fixture.renderer.test_render_admission_hook = .{ .context = &facts, .call = AdmissionFacts.call };
    defer fixture.renderer.test_render_admission_hook = null;
    const token = try fixture.renderer.acquireDeviceQuiescence();
    var held = true;
    defer if (held) fixture.renderer.releaseDeviceQuiescence(token) catch unreachable;
    const before = fixture.renderer.callObservation();
    var output: [512]f32 = @splat(1);
    fixture.renderer.renderFromAdapter(&output, 256, 2);
    try t.expectEqual(@as(usize, 1), facts.count);
    try t.expectEqual(@as(?u8, 2), facts.values[0].cas_observed);
    try t.expect(facts.values[0].adapter);
    try t.expectEqualDeep(before, fixture.renderer.callObservation());
    for (output) |sample| try t.expectEqual(@as(f32, 0), sample);
    try fixture.renderer.releaseDeviceQuiescence(token);
    held = false;
    fixture.renderer.render(&output, 256, 2);
    try t.expectEqual(@as(usize, 2), facts.count);
    try t.expect(facts.values[1].cas_observed == null and !facts.values[1].adapter);
    try t.expectEqual(before.sequence + 2, fixture.renderer.callObservation().sequence);
}

// A real owned-copy consumer of the production sink. No allocation, waiting,
// file I/O, or retained callback/adapter slice occurs in observe.
const SemanticAudioProbe = struct {
    const Event = audio.device.SemanticAudioEvent;
    events: [256]Event = undefined,
    samples: [16_384]f32 = undefined,
    event_count: usize = 0,
    sample_count: usize = 0,
    callback_thread: ?std.Thread.Id = null,
    incomplete: bool = false,

    fn observe(raw: *anyopaque, event: Event) void {
        const self: *SemanticAudioProbe = @ptrCast(@alignCast(raw));
        if (event == .callback_begin) self.callback_thread = std.Thread.getCurrentId();
        if (self.event_count == self.events.len) {
            self.incomplete = true;
            return;
        }
        var owned = event;
        if (owned == .pcm) {
            const count = owned.pcm.samples.len;
            if (count > self.samples.len - self.sample_count) {
                self.incomplete = true;
                return;
            }
            const destination = self.samples[self.sample_count..][0..count];
            @memcpy(destination, owned.pcm.samples);
            self.sample_count += count;
            owned.pcm.samples = destination;
        }
        self.events[self.event_count] = owned;
        self.event_count += 1;
    }

    fn attach(self: *SemanticAudioProbe, backend: *audio.RuntimeMiniaudioBackend) !void {
        const token = try backend.renderer.acquireDeviceQuiescence();
        defer backend.renderer.releaseDeviceQuiescence(token) catch unreachable;
        try backend.attachSemanticAudioQuiescent(.{ .context = self, .call = observe }, token);
        try t.expectError(error.InvalidState, backend.attachSemanticAudioQuiescent(.{ .context = self, .call = observe }, token));
        // An opened device has not yet been closed/joined. An idle callback gap
        // is not the backend's final detach boundary, even with a valid token.
        try t.expectError(error.InvalidState, backend.detachSemanticAudioQuiescent(token));
    }

    fn stopAndDetach(_: *SemanticAudioProbe, backend: *audio.RuntimeMiniaudioBackend) void {
        backend.stop();
        if (backend.adapter.semantic_audio == null) return;
        const token = backend.renderer.acquireDeviceQuiescence() catch unreachable;
        defer backend.renderer.releaseDeviceQuiescence(token) catch unreachable;
        backend.detachSemanticAudioQuiescent(token) catch unreachable;
    }
};

test "production semantic audio copies exact submitted pending and generated discard without changing accounting" {
    const ordinary = try Fixture.create();
    defer ordinary.destroy();
    const observed = try Fixture.create();
    defer observed.destroy();
    const probe = try a.create(SemanticAudioProbe);
    defer a.destroy(probe);
    probe.* = .{};
    try probe.attach(observed.backend);
    defer probe.stopAndDetach(observed.backend);
    var plain: [1097 * 2]f32 = undefined;
    var captured: [1097 * 2]f32 = undefined;
    try audio.RuntimeMiniaudioBackend.DriverTest.callbackUnstarted(ordinary.backend, &plain, 1097);
    try audio.RuntimeMiniaudioBackend.DriverTest.callbackUnstarted(observed.backend, &captured, 1097);
    try t.expectEqualSlices(u8, std.mem.sliceAsBytes(&plain), std.mem.sliceAsBytes(&captured));
    try t.expectEqualDeep(ordinary.backend.adapter.accounting(), observed.backend.adapter.accounting());
    try t.expectEqual(@as(usize, 4), probe.event_count);
    const begin = probe.events[0].callback_begin;
    try t.expect(begin.output_present);
    try t.expectEqual(@as(u32, 1097), begin.frame_count);
    try t.expectEqual(@as(u16, 2), begin.channels);
    try t.expectEqual(@as(u64, 1), begin.device_epoch);
    try t.expectEqual(@as(u64, 0), begin.accounting.generated_frames);
    try t.expect(!probe.events[1].loss_acquired);
    const submitted = probe.events[2].pcm;
    try t.expectEqual(.submitted, submitted.disposition);
    try t.expectEqual(@as(?u64, 0), submitted.first_frame);
    try t.expectEqual(@as(u64, 1), submitted.device_epoch);
    try t.expectEqualSlices(u8, std.mem.sliceAsBytes(&captured), std.mem.sliceAsBytes(submitted.samples));
    const returned = probe.events[3].callback_return;
    try t.expectEqual(.completed, returned.kind);
    try t.expect(returned.failure == null);
    try t.expectEqualDeep(observed.backend.adapter.accounting(), returned.accounting);
    try t.expectEqual(@as(u64, 183), returned.accounting.pending_frames);
    // Reusing the caller output cannot change the sink's already-owned copy.
    @memset(&captured, -1);
    try t.expectEqualSlices(u8, std.mem.sliceAsBytes(&plain), std.mem.sliceAsBytes(submitted.samples));

    var pending: [366]f32 = undefined;
    @memcpy(&pending, observed.backend.adapter.pending[observed.backend.adapter.pending_start..][0..pending.len]);
    ordinary.backend.stop();
    observed.backend.stop();
    try t.expect(observed.backend.adapter.semantic_audio != null); // Still pinned after join/flush.
    try t.expectEqualDeep(ordinary.backend.adapter.accounting(), observed.backend.adapter.accounting());
    try t.expectEqual(@as(usize, 6), probe.event_count);
    const discarded = probe.events[4].pcm;
    try t.expectEqual(.discarded_pending, discarded.disposition);
    try t.expectEqual(@as(?u64, 1097), discarded.first_frame);
    try t.expectEqual(@as(u64, 1), discarded.device_epoch);
    try t.expectEqualSlices(u8, std.mem.sliceAsBytes(&pending), std.mem.sliceAsBytes(discarded.samples));
    const changed = probe.events[5].epoch_changed;
    try t.expectEqualDeep(observed.backend.adapter.last_flush.?, changed.flush);
    try t.expectEqualDeep(observed.backend.adapter.accounting(), changed.accounting);
    try t.expectEqual(@as(u64, 2), changed.accounting.device_epoch);
    try t.expectEqual(@as(u64, 183), changed.accounting.flushed_frames);
    try t.expectEqual(@as(u64, 0), changed.accounting.pending_frames);

    for ([_]*Fixture{ ordinary, observed }) |fixture| {
        try fixture.control.submitShutdown();
        _ = try fixture.control.controlTick(runtime.max_control_drain);
        try fixture.backend.drainShutdown();
    }
    try t.expectEqual(@as(usize, 7), probe.event_count);
    const generated = probe.events[6].pcm;
    try t.expectEqual(.discarded_generated, generated.disposition);
    try t.expectEqual(@as(?u64, 1280), generated.first_frame);
    try t.expectEqual(@as(u64, 2), generated.device_epoch);
    try t.expectEqual(@as(usize, 512), generated.samples.len);
    try t.expectEqualSlices(u8, std.mem.sliceAsBytes(ordinary.backend.adapter.pending[0..512]), std.mem.sliceAsBytes(generated.samples));
    try t.expectEqualDeep(ordinary.backend.adapter.accounting(), observed.backend.adapter.accounting());
    const accounting = observed.backend.adapter.accounting();
    try t.expectEqual(accounting.generated_frames, accounting.submitted_frames + accounting.pending_frames + accounting.flushed_frames);
    try t.expectEqual(@as(u64, 439), accounting.flushed_frames);
    try t.expect(!probe.incomplete);
}

test "production semantic audio preserves unsupported callback returns and actual fallback zero PCM" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const probe = try a.create(SemanticAudioProbe);
    defer a.destroy(probe);
    probe.* = .{};
    try probe.attach(fixture.backend);
    defer probe.stopAndDetach(fixture.backend);
    const before = fixture.backend.adapter.accounting();
    try audio.RuntimeMiniaudioBackend.DriverTest.callbackUnstarted(fixture.backend, null, 7);
    try t.expectEqual(@as(usize, 2), probe.event_count);
    try t.expect(!probe.events[0].callback_begin.output_present);
    try t.expectEqual(.no_output, probe.events[1].callback_return.kind);
    try t.expect(probe.events[1].callback_return.failure == null);
    try t.expect(fixture.backend.signalLost());
    var output: [14]f32 = @splat(1);
    try audio.RuntimeMiniaudioBackend.DriverTest.callbackUnstarted(fixture.backend, &output, 7);
    try t.expectEqual(@as(usize, 6), probe.event_count);
    try t.expect(probe.events[3].loss_acquired);
    const fallback = probe.events[4].pcm;
    try t.expectEqual(.submitted, fallback.disposition);
    try t.expect(fallback.first_frame == null);
    try t.expectEqual(@as(usize, 14), fallback.samples.len);
    try t.expectEqualSlices(u8, std.mem.sliceAsBytes(&output), std.mem.sliceAsBytes(fallback.samples));
    for (fallback.samples) |sample| try t.expectEqual(@as(f32, 0), sample);
    try t.expectEqual(.loss_zero, probe.events[5].callback_return.kind);
    try t.expect(probe.events[5].callback_return.failure == null);
    try t.expectEqualDeep(before, fixture.backend.adapter.accounting());
    try t.expect(!probe.incomplete);
}

test "production semantic audio retains its sink until actual null-device callback join" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const probe = try a.create(SemanticAudioProbe);
    defer a.destroy(probe);
    probe.* = .{};
    try probe.attach(fixture.backend);
    defer probe.stopAndDetach(fixture.backend);
    const caller = std.Thread.getCurrentId();
    const before = fixture.renderer.telemetry.snapshot().callback_count;
    try fixture.backend.start();
    try waitForCallback(fixture.backend, before);
    try t.expectError(error.DrainPending, fixture.renderer.acquireDeviceQuiescence());
    fixture.backend.stop();
    try t.expect(!fixture.backend.callback_registered and !fixture.backend.context_initialized);
    try t.expect(probe.callback_thread != null and probe.callback_thread.? != caller);
    try t.expect(fixture.backend.adapter.semantic_audio != null);
    try t.expect(!probe.incomplete);
    const stopped_events = probe.event_count;
    try std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake);
    try t.expectEqual(stopped_events, probe.event_count);
    probe.stopAndDetach(fixture.backend);
    try t.expect(fixture.backend.adapter.semantic_audio == null);
}

test "semantic offline audio replay attachment rejects system open before effects and retains native null join" {
    const fixture = try Fixture.createUnopened();
    defer fixture.destroy();
    const probe = try a.create(SemanticAudioProbe);
    defer a.destroy(probe);
    probe.* = .{};
    defer probe.stopAndDetach(fixture.backend);
    const token = try fixture.renderer.acquireDeviceQuiescence();
    var held = true;
    defer if (held) fixture.renderer.releaseDeviceQuiescence(token) catch unreachable;
    const sink: audio.device.SemanticAudioSink = .{ .context = probe, .call = SemanticAudioProbe.observe };
    try fixture.backend.attachSemanticAudioReplayQuiescent(sink, token);
    try t.expect(fixture.backend.semantic_audio_replay);
    var system = config;
    system.backend = .system;
    try t.expectError(error.InvalidArgument, fixture.backend.open(system));
    try t.expectEqual(.closed, fixture.backend.state);
    try t.expect(!fixture.backend.context_initialized and !fixture.backend.callback_registered);
    try t.expect(fixture.backend.output == null);
    try t.expectEqual(@as(u32, 0), fixture.backend.generation);
    try t.expectEqual(@as(usize, 0), probe.event_count);
    try fixture.backend.open(config);
    try t.expectEqual(.null_backend, fixture.backend.output.?.record.backend);
    try fixture.renderer.releaseDeviceQuiescence(token);
    held = false;
    const before = fixture.renderer.telemetry.snapshot().callback_count;
    try fixture.backend.start();
    try waitForCallback(fixture.backend, before);
    try t.expectError(error.DrainPending, fixture.renderer.acquireDeviceQuiescence());
    fixture.backend.stop();
    try t.expect(!fixture.backend.context_initialized and !fixture.backend.callback_registered);
    try t.expect(probe.callback_thread != null);
    try t.expect(fixture.backend.semantic_audio_replay and fixture.backend.adapter.semantic_audio != null);
    probe.stopAndDetach(fixture.backend);
    try t.expect(!fixture.backend.semantic_audio_replay and fixture.backend.adapter.semantic_audio == null);
}

test "semantic offline audio replay attachment validates the native already-open null device and token" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const probe = try a.create(SemanticAudioProbe);
    defer a.destroy(probe);
    probe.* = .{};
    const stale = try fixture.renderer.acquireDeviceQuiescence();
    try fixture.renderer.releaseDeviceQuiescence(stale);
    const sink: audio.device.SemanticAudioSink = .{ .context = probe, .call = SemanticAudioProbe.observe };
    try t.expectError(error.InvalidState, fixture.backend.attachSemanticAudioReplayQuiescent(sink, stale));
    try t.expect(!fixture.backend.semantic_audio_replay and fixture.backend.adapter.semantic_audio == null);
    defer probe.stopAndDetach(fixture.backend);
    const token = try fixture.renderer.acquireDeviceQuiescence();
    var held = true;
    defer if (held) fixture.renderer.releaseDeviceQuiescence(token) catch unreachable;
    try fixture.backend.attachSemanticAudioReplayQuiescent(sink, token);
    try fixture.renderer.releaseDeviceQuiescence(token);
    held = false;
    try t.expect(fixture.backend.semantic_audio_replay);
    var output: [14]f32 = undefined;
    try audio.RuntimeMiniaudioBackend.DriverTest.callbackUnstarted(fixture.backend, &output, 7);
    try t.expectEqual(.completed, probe.events[3].callback_return.kind);
    try t.expectEqual(@as(u64, 7), fixture.backend.adapter.submitted_frames);
    try t.expect(!probe.incomplete);
}

const SemanticAdmissionProbe = struct {
    audio_probe: SemanticAudioProbe = .{},
    waits: std.atomic.Value(u32) = .init(0),
    waiting: std.atomic.Value(bool) = .init(false),
    cancelled: std.atomic.Value(bool) = .init(false),
    wait_after_first: bool = false,
    fn observe(raw: *anyopaque, event: audio.device.SemanticAudioEvent) void {
        const self: *SemanticAdmissionProbe = @ptrCast(@alignCast(raw));
        SemanticAudioProbe.observe(&self.audio_probe, event);
    }
    fn waitCallback(raw: *anyopaque, expected_stop: *const std.atomic.Value(bool)) audio.device.SemanticCallbackAdmission {
        const self: *SemanticAdmissionProbe = @ptrCast(@alignCast(raw));
        const previous = self.waits.fetchAdd(1, .acq_rel);
        if (!self.wait_after_first or previous == 0) return .admit;
        self.waiting.store(true, .release);
        while (!expected_stop.load(.acquire)) std.atomic.spinLoopHint();
        self.cancelled.store(true, .release);
        return .cancel_pending;
    }
    fn sink(self: *SemanticAdmissionProbe) audio.device.SemanticAudioSink {
        return .{ .context = self, .call = observe, .wait_callback = waitCallback };
    }
};

test "capture rejects offline callback admission while admitted replay callback remains real" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const probe = try a.create(SemanticAdmissionProbe);
    defer a.destroy(probe);
    probe.* = .{};
    defer probe.audio_probe.stopAndDetach(fixture.backend);
    const token = try fixture.renderer.acquireDeviceQuiescence();
    try t.expectError(error.InvalidState, fixture.backend.attachSemanticAudioQuiescent(probe.sink(), token));
    try t.expect(fixture.backend.adapter.semantic_audio == null and !fixture.backend.semantic_audio_replay);
    try fixture.backend.attachSemanticAudioReplayQuiescent(probe.sink(), token);
    try fixture.renderer.releaseDeviceQuiescence(token);
    var output: [14]f32 = undefined;
    try audio.RuntimeMiniaudioBackend.DriverTest.callbackUnstarted(fixture.backend, &output, 7);
    try t.expectEqual(@as(u32, 1), probe.waits.load(.acquire));
    try t.expectEqual(@as(u64, 7), fixture.backend.adapter.submitted_frames);
    try t.expectEqual(.completed, probe.audio_probe.events[3].callback_return.kind);
    try t.expect(!probe.audio_probe.incomplete);
}

test "offline null timer wake cancels only at genuine stop without logical callback or PCM" {
    const fixture = try Fixture.create();
    defer fixture.destroy();
    const probe = try a.create(SemanticAdmissionProbe);
    defer a.destroy(probe);
    probe.* = .{ .wait_after_first = true };
    defer probe.audio_probe.stopAndDetach(fixture.backend);
    const token = try fixture.renderer.acquireDeviceQuiescence();
    try fixture.backend.attachSemanticAudioReplayQuiescent(probe.sink(), token);
    try fixture.renderer.releaseDeviceQuiescence(token);
    try fixture.backend.start();
    var attempts: usize = 0;
    while (!probe.waiting.load(.acquire) and attempts < 2000) : (attempts += 1)
        try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
    if (!probe.waiting.load(.acquire)) {
        fixture.backend.stop();
        return error.CallbackTimeout;
    }
    // The second native wake is parked before any semantic event or DSP touch.
    const submitted_before = fixture.backend.adapter.submitted_frames;
    const generated_before = fixture.backend.adapter.accounting().generated_frames;
    fixture.backend.stop();
    try t.expect(probe.cancelled.load(.acquire));
    try t.expect(!fixture.backend.context_initialized and !fixture.backend.callback_registered);
    try t.expectEqual(submitted_before, fixture.backend.adapter.submitted_frames);
    try t.expectEqual(generated_before, fixture.backend.adapter.accounting().generated_frames);
    var begins: usize = 0;
    var submitted_pcm: usize = 0;
    for (probe.audio_probe.events[0..probe.audio_probe.event_count]) |event| switch (event) {
        .callback_begin => begins += 1,
        .pcm => |pcm| if (pcm.disposition == .submitted) {
            submitted_pcm += 1;
        },
        else => {},
    };
    try t.expectEqual(@as(usize, 1), begins);
    try t.expectEqual(@as(usize, 1), submitted_pcm);
    try t.expect(!probe.audio_probe.incomplete);
}

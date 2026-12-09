const std = @import("std");
const audio = @import("bugu_audio");
const music = audio.music;
const trace = music.trace;
const fixture = @import("sme-early-bank-fixture");
const a = std.testing.allocator;
const Run = struct {
    control: *audio.ControlRuntime,
    renderer: *audio.RuntimeRenderer,
    owner: *music.MusicRuntime,
    backend: audio.RuntimeOfflineBackend,
    callback: u32,
    frame: u32 = 0,
    output: std.ArrayList(f32) = .empty,
    phases: std.ArrayList(music.PhaseReceipt) = .empty,
    replay: ?[]const trace.Input = null,
    replay_at: usize = 0,
    tick_number: u64 = 0,
    pub fn create(bytes: []const u8, callback: u32, quantum: u32) !*Run {
        const control = try audio.ControlRuntime.create(a);
        errdefer a.destroy(control);
        const renderer = try a.create(audio.RuntimeRenderer);
        errdefer a.destroy(renderer);
        renderer.initInPlace(control, 48000);
        const owner = try music.MusicRuntime.create(a, control, renderer, bytes, .{ .seed = 26, .quantum_frames = quantum });
        const self = try a.create(Run);
        errdefer a.destroy(self);
        // Construct the large FIFO only at its final heap address. The same
        // public parameter validation already succeeded during owner creation.
        self.control = control;
        self.renderer = renderer;
        self.owner = owner;
        self.callback = callback;
        self.frame = 0;
        self.output = .empty;
        self.phases = .empty;
        self.replay = null;
        self.replay_at = 0;
        self.tick_number = 0;
        try self.backend.initInPlace(renderer, quantum, 2);
        return self;
    }
    pub fn submit(self: *Run, id: u64, payload: music.MusicRequestPayload) !void {
        if (self.replay == null) try self.owner.submit(self.owner.bankGeneration(), .{ .request_id = id, .payload = payload });
    }
    pub fn update(self: *Run) !void {
        self.tick_number += 1;
        if (self.replay) |inputs| {
            const first = self.replay_at;
            while (self.replay_at < inputs.len and inputs[self.replay_at].position.control_tick == self.tick_number) self.replay_at += 1;
            try self.owner.replayUpdate(inputs[first..self.replay_at]);
        } else try self.owner.update();
        while (self.owner.pollReceipt()) |receipt| if (receipt == .phase_terminal) try self.phases.append(a, receipt.phase_terminal);
    }
    pub fn publish(self: *Run) !void {
        _ = try self.control.controlTick(audio.runtime.max_control_drain);
    }
    pub fn renderTo(self: *Run, end: u32) !void {
        while (self.frame < end) {
            const count = @min(self.callback, end - self.frame);
            const pcm = try self.backend.renderFrames(a, count);
            defer a.free(pcm);
            try self.output.appendSlice(a, pcm);
            self.frame += count;
        }
    }
    pub fn sfx(self: *Run) !void {
        const lease = try self.owner.acquireSound(self.owner.bankGeneration(), fixture.sound_sfx);
        defer lease.release();
        const instance = try self.control.reserveInstance();
        try self.control.submitPlay(.{ .instance = instance, .owner = lease.owner, .params = .{ .loop = true, .bus = .sfx, .gain = 0.25, .lowpass_hz = 24000, .pan = -1 } });
    }
    pub fn destroy(self: *Run) void {
        self.owner.beginShutdown() catch unreachable;
        // A full ordinary queue can precede the reserved shutdown command.
        // Advance actual bounded Control/Render work; never pre-poll music
        // receipts or clear ownership fields to make teardown appear complete.
        for (0..audio.runtime.command_capacity / audio.runtime.max_control_drain + 8) |_| {
            if (!self.owner.control_torn_down) {
                _ = self.control.controlTick(audio.runtime.max_control_drain) catch unreachable;
                var output: [512 * 2]f32 = undefined;
                self.backend.adapter.renderChecked(&output, 512) catch unreachable;
            }
            const report = self.owner.destroyQuiescent() catch |err| switch (err) {
                error.DrainPending => continue,
                else => @panic(@errorName(err)),
            };
            self.finishStorage(report);
            return;
        }
        @panic("real compatibility shutdown did not drain");
    }
    fn finishStorage(self: *Run, report: anytype) void {
        std.testing.expectEqual(@as(u64, 0), report.sample_leases) catch unreachable;
        std.testing.expectEqual(@as(u64, 0), report.live_instances) catch unreachable;
        a.destroy(self.renderer);
        a.destroy(self.control);
        self.output.deinit(a);
        self.phases.deinit(a);
        a.destroy(self);
    }
};
fn scenario(run: *Run, with_music: bool, with_sfx: bool) !void {
    if (with_music) try run.submit(1, .{ .set_state = .{ .state = fixture.state_calm } });
    try run.update();
    try run.publish();
    try run.renderTo(1024);
    try run.update();
    if (with_music) try run.submit(2, .{ .set_state = .{ .state = fixture.state_active } });
    if (with_sfx) try run.sfx();
    try run.update();
    try run.publish();
    try run.renderTo(6144);
    try run.update();
    if (with_music) try run.submit(3, .pause);
    try run.update();
    try run.publish();
    try run.renderTo(7168);
    try run.update();
    if (with_music) try std.testing.expectEqual(.paused, (try run.owner.snapshot()).state);
    try run.renderTo(8192);
    if (with_music) try run.submit(4, .@"resume");
    try run.update();
    try run.publish();
    try run.renderTo(9216);
    try run.update();
    if (with_music) try std.testing.expectEqual(.playing, (try run.owner.snapshot()).state);
}
fn encode(comptime T: type, run: *Run, values: []const T) ![]u8 {
    const buffer = try a.alloc(u8, 4 * 1024 * 1024);
    defer a.free(buffer);
    const bytes = try trace.encode(T, buffer, run.owner.recordingHeader(), values);
    return a.dupe(u8, bytes);
}
fn peak(samples: []const f32) f32 {
    var value: f32 = 0;
    for (samples) |sample| value = @max(value, @abs(sample));
    return value;
}
fn rms(samples: []const f32) f64 {
    var sum: f64 = 0;
    for (samples) |sample| sum += @as(f64, sample) * sample;
    return @sqrt(sum / @as(f64, @floatFromInt(samples.len)));
}

test "TASK026 public compiled resident music and submitPlay share actual offline PCM and canonical replay partitions" {
    const bytes = try fixture.build(a);
    defer a.free(bytes);
    const baseline = try Run.create(bytes, 256, 256);
    defer baseline.destroy();
    try scenario(baseline, true, true);
    try std.testing.expect(baseline.owner.recordingHeader().complete);
    try std.testing.expectEqual(@as(usize, 4), baseline.phases.items.len);
    for (baseline.phases.items, [_]u64{ 128, 4928, 6272, 8320 }) |phase, frame| {
        try std.testing.expectEqual(.executed, phase.outcome);
        try std.testing.expectEqual(frame, phase.effective_frame);
    }
    try std.testing.expectEqual(fixture.state_active, (try baseline.owner.snapshot()).committed_state);
    try std.testing.expect(peak(baseline.output.items) > 0.1);
    try std.testing.expect(rms(baseline.output.items) > 0.01);
    try std.testing.expectEqual(@as(f32, 0), peak(baseline.output.items[0 .. 128 * 2]));
    try std.testing.expect(@abs(baseline.output.items[128 * 2]) > 0.01);
    try std.testing.expect(@abs(baseline.output.items[152 * 2]) > 0.05);
    var layers: usize = 0;
    for (baseline.owner.scheduleRecords()) |entry| if (entry == .event and entry.event.kind == .layer and entry.event.planned_frame == 4928) {
        try std.testing.expectEqual(@as(u64, 0), entry.event.cursor);
        layers += 1;
    };
    // The atomic phase includes source stop and target start, each with two
    // actual render layer observations. Their cursor is sampled at the gate.
    try std.testing.expectEqual(@as(usize, 4), layers);
    const schedule = try encode(trace.ScheduleEntry, baseline, baseline.owner.scheduleRecords());
    defer a.free(schedule);
    // Actual c8983b3/merged comparison: the rebuilt minor1 bank header changes;
    // all30 scenario records and PCM remain identical. See author-canonical-differences.json.
    var golden: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&golden, "513dc375f519a27652165cb7267c0c9e9da99ff3fd9bd7259293d9a2ea44c0a4");
    try std.testing.expectEqualSlices(u8, &golden, &trace.replay.hashPcm(schedule));
    const input_bytes = try encode(trace.Input, baseline, baseline.owner.replayInputs());
    defer a.free(input_bytes);
    var decoded = try trace.decodeInputEnvelope(a, trace.inputEnvelope(baseline.owner.recordingHeader(), input_bytes), 4096);
    defer decoded.deinit();
    for ([_]u32{ 1, 127, 256, 300, 513 }) |callback| {
        const candidate = try Run.create(bytes, callback, 256);
        defer candidate.destroy();
        try candidate.owner.validateReplayHeader(decoded.header);
        candidate.replay = decoded.records;
        try scenario(candidate, true, true);
        try std.testing.expectEqual(decoded.records.len, candidate.replay_at);
        const canonical = try encode(trace.ScheduleEntry, candidate, candidate.owner.scheduleRecords());
        defer a.free(canonical);
        try std.testing.expectEqualSlices(u8, schedule, canonical);
        for (baseline.output.items, candidate.output.items) |expected, actual| try std.testing.expectApproxEqAbs(expected, actual, 0.000001);
    }
    std.debug.print("TASK026 canonical schedule sha256={x}; ReplayInputV2 bytes={d}; PCM peak={d:.6} RMS={d:.6}\n", .{ trace.replay.hashPcm(schedule), input_bytes.len, peak(baseline.output.items), rms(baseline.output.items) });
}

test "TASK026 music pause freezes only music; actual SFX is additive and continues" {
    const bytes = try fixture.build(a);
    defer a.free(bytes);
    const music_only = try Run.create(bytes, 127, 256);
    defer music_only.destroy();
    const sfx_only = try Run.create(bytes, 300, 256);
    defer sfx_only.destroy();
    const mixed = try Run.create(bytes, 513, 256);
    defer mixed.destroy();
    try scenario(music_only, true, false);
    try scenario(sfx_only, false, true);
    try scenario(mixed, true, true);
    for (music_only.output.items, sfx_only.output.items, mixed.output.items) |m, sfx, actual| try std.testing.expectApproxEqAbs(m + sfx, actual, 0.000001);
    try std.testing.expectEqual(@as(f32, 0), peak(music_only.output.items[6272 * 2 .. 8320 * 2]));
    try std.testing.expect(peak(mixed.output.items[7168 * 2 .. 8192 * 2]) > 0.01);
    // Pause/resume preserves the exact next resident music sample/cursor.
    for (0..128) |offset| try std.testing.expectApproxEqAbs(music_only.output.items[(6272 - 1200 + offset) * 2], music_only.output.items[(8320 + offset) * 2], 0.000001);
}

test "TASK026 public owner generation capabilities and bounded ingress reject explicitly" {
    const bytes = try fixture.build(a);
    defer a.free(bytes);
    const run = try Run.create(bytes, 256, 256);
    defer run.destroy();
    try std.testing.expect(music.capabilities.runtime and music.capabilities.resident_runtime and !music.capabilities.full_runtime);
    try std.testing.expectError(error.InvalidState, music.MusicRuntime.create(a, run.control, run.renderer, bytes, .{}));
    try std.testing.expectError(error.StaleAssetGeneration, run.owner.submit(@enumFromInt(fixture.generation + 1), .{ .request_id = 1, .payload = .pause }));
    try std.testing.expectError(error.UnsupportedOperation, run.owner.submit(run.owner.bankGeneration(), .{ .request_id = 1, .payload = .{ .trigger_stinger = @enumFromInt(1) } }));
    try std.testing.expectError(error.UnsupportedOperation, run.submit(1, .{ .set_context = .{ .key = @enumFromInt(1), .value = .{ .boolean = true } } }));
    try std.testing.expect(run.owner.pollReceipt() == null);
    try std.testing.expectEqual(@as(usize, 0), run.owner.replayInputs().len);
    try std.testing.expectEqual(@as(usize, 0), run.owner.scheduleRecords().len);
    for (1..33) |id| try run.submit(id, .{ .set_state = .{ .state = fixture.state_calm } });
    try std.testing.expectError(error.CommandQueueFull, run.submit(33, .pause));
    try run.update();
    try run.publish();
    try run.renderTo(256);
    try run.update();
    try std.testing.expectEqual(@as(usize, 2), run.renderer.activeVoiceCount());
    try std.testing.expectEqual(@as(usize, 1), run.phases.items.len);
}

test "TASK026 rapid supersede cancels real pending plan without half groups" {
    const bytes = try fixture.build(a);
    defer a.free(bytes);
    const run = try Run.create(bytes, 1, 256);
    defer run.destroy();
    try run.submit(1, .{ .set_state = .{ .state = fixture.state_calm } });
    try run.update();
    try run.publish();
    try run.renderTo(256);
    try run.update();
    try run.submit(2, .{ .set_state = .{ .state = fixture.state_active } });
    try run.update();
    try run.publish();
    try run.renderTo(512);
    try run.submit(3, .{ .set_state = .{ .state = fixture.state_calm } });
    try run.update();
    try run.publish();
    try run.renderTo(768);
    try run.update();
    try run.renderTo(5120);
    try run.update();
    try std.testing.expectEqual(fixture.state_calm, (try run.owner.snapshot()).committed_state);
    try std.testing.expectEqual(@as(usize, 2), run.renderer.activeVoiceCount());
    try std.testing.expectEqual(@as(usize, 2), run.phases.items.len);
    try std.testing.expectEqual(.cancelled, run.phases.items[1].outcome);
}

test "TASK026 full shared command queue rolls back complete group and every lease" {
    const bytes = try fixture.build(a);
    defer a.free(bytes);
    const run = try Run.create(bytes, 256, 256);
    defer run.destroy();
    for (0..audio.runtime.normal_command_capacity) |_| try run.control.submitBus(.{ .bus = .sfx, .gain = 1, .ramp_frames = 0 });
    try run.submit(1, .{ .set_state = .{ .state = fixture.state_calm } });
    try std.testing.expectError(error.CommandQueueFull, run.update());
    // Failed publication has no audible group. Its prepared owners may retain
    // exact retired-group credits until the next real Control collection.
    try std.testing.expectEqual(@as(u64, 0), run.renderer.renderFrame());
    try std.testing.expectEqual(@as(usize, 0), run.renderer.activeVoiceCount());
    try std.testing.expect(run.owner.pending == null);
    for (0..8) |_| try run.publish();
    try run.renderTo(256);
    try run.update();
    try std.testing.expectEqual(@as(u64, 0), (try run.owner.snapshot()).outstanding_sample_leases);
    try std.testing.expectEqual(@as(u32, 0), run.control.telemetry().live_instances);
    try std.testing.expectEqual(@as(usize, 0), run.renderer.activeVoiceCount());
    try std.testing.expectEqual(@as(f32, 0), peak(run.output.items));
}

test "TASK026 SFX consumes the same finite voice budget and music group fails atomically" {
    const bytes = try fixture.build(a);
    defer a.free(bytes);
    const run = try Run.create(bytes, 127, 256);
    defer run.destroy();
    for (0..audio.runtime.max_render_voices - 1) |_| try run.sfx();
    try run.publish();
    try run.renderTo(256);
    try run.submit(1, .{ .set_state = .{ .state = fixture.state_calm } });
    try std.testing.expectError(error.VoiceBudgetExceeded, run.update());
    try std.testing.expectEqual(@as(usize, audio.runtime.max_render_voices - 1), run.renderer.activeVoiceCount());
    try std.testing.expectEqual(@as(u32, audio.runtime.max_render_voices - 1), run.control.telemetry().live_instances);
    try std.testing.expectEqual(@as(usize, 0), run.phases.items.len);
}

test "TASK026 public request before on after bar respects safe lead and strict next bar" {
    const bytes = try fixture.build(a);
    defer a.free(bytes);
    for ([_]u32{ 4799, 4927, 4928, 4929 }, [_]u64{ 4928, 9728, 9728, 9728 }) |request_frame, expected| {
        const run = try Run.create(bytes, 127, 1);
        defer run.destroy();
        try run.submit(1, .{ .set_state = .{ .state = fixture.state_calm } });
        try run.update();
        try run.publish();
        try run.renderTo(request_frame);
        try run.update();
        try run.submit(2, .{ .set_state = .{ .state = fixture.state_active } });
        try run.update();
        try run.publish();
        try run.renderTo(@intCast(expected + 1));
        try run.update();
        try std.testing.expectEqual(expected, run.phases.items[1].effective_frame);
        try std.testing.expectEqual(.executed, run.phases.items[1].outcome);
    }
}

test "TASK026 delayed actual publication is recorded and late startup has no partial PCM" {
    const bytes = try fixture.build(a);
    defer a.free(bytes);
    const run = try Run.create(bytes, 300, 256);
    defer run.destroy();
    try run.submit(1, .{ .set_state = .{ .state = fixture.state_active } });
    try run.update();
    // Real production Control queue is deliberately not drained until the first
    // target-entry frame is already rendered. The gate must reject this batch.
    try run.renderTo(256);
    try run.publish();
    try run.renderTo(512);
    try run.update();
    try std.testing.expectEqual(@as(f32, 0), peak(run.output.items));
    try std.testing.expectEqual(.cancelled, run.phases.items[0].outcome);
    var found = false;
    for (run.owner.replayInputs()) |input| if (input.payload == .admission) {
        try std.testing.expectEqual(.late, input.payload.admission.disposition);
        try std.testing.expectEqual(@as(u64, 256), input.payload.admission.frame);
        found = true;
    };
    try std.testing.expect(found);
    try std.testing.expectEqual(fixture.state_calm, (try run.owner.snapshot()).committed_state);
    try std.testing.expectEqual(@as(usize, 0), run.renderer.activeVoiceCount());
    try std.testing.expect(!(try run.owner.snapshot()).pending);
}

test "TASK026 invalid compiled bytes fail before owner attachment" {
    const control = try audio.ControlRuntime.create(a);
    defer a.destroy(control);
    const renderer = try a.create(audio.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.* = audio.RuntimeRenderer.init(control, 48000);
    try std.testing.expectError(error.TruncatedBank, music.MusicRuntime.create(a, control, renderer, "bad", .{}));
    try std.testing.expect(control.music_runtime == null and renderer.music_trace == null);
    try control.destroy();
}

test "TASK026 delayed publication ReplayInputV2 recomputes gates and rejects a forged gate fact" {
    const bytes = try fixture.build(a);
    defer a.free(bytes);
    const original = try Run.create(bytes, 127, 256);
    defer original.destroy();
    try original.submit(1, .{ .set_state = .{ .state = fixture.state_calm } });
    try original.update();
    try original.renderTo(256);
    try original.publish();
    try original.renderTo(512);
    try original.update();
    const inputs = try a.dupe(trace.Input, original.owner.replayInputs());
    defer a.free(inputs);
    for ([_]bool{ false, true }) |forge| {
        const replay = try Run.create(bytes, 513, 256);
        defer replay.destroy();
        const altered = try a.dupe(trace.Input, inputs);
        defer a.free(altered);
        if (forge) for (altered) |*input| {
            if (input.payload == .admission) input.payload.admission.gate += 1;
        };
        replay.replay = altered;
        try replay.update();
        try replay.renderTo(256);
        try replay.publish();
        try replay.renderTo(512);
        if (forge) try std.testing.expectError(error.ReplayMismatch, replay.update()) else {
            try replay.update();
            try std.testing.expectEqualSlices(f32, original.output.items, replay.output.items);
            try std.testing.expectEqualDeep(original.owner.scheduleRecords(), replay.owner.scheduleRecords());
        }
    }
}

test "TASK026 valid compiled unsupported bus automation rejects instead of silent success" {
    const bank = @import("sme-bank");
    const bytes = try fixture.build(a);
    defer a.free(bytes);
    var loaded = try bank.MusicBank.load(a, bytes);
    defer loaded.deinit();
    var modified = loaded.tables;
    var bus = loaded.tables.buses[0];
    bus.gain_db = -3;
    modified.buses = &.{bus};
    const unsupported = try bank.build(a, .{ .metadata = loaded.metadata, .tables = modified });
    defer a.free(unsupported);
    const control = try audio.ControlRuntime.create(a);
    defer a.destroy(control);
    const renderer = try a.create(audio.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.* = audio.RuntimeRenderer.init(control, 48000);
    try std.testing.expectError(error.UnsupportedCapability, music.MusicRuntime.create(a, control, renderer, unsupported, .{}));
    try std.testing.expect(control.music_runtime == null);
    try control.destroy();
}

test "TASK026 shutdown without polling terminal receipts reclaims all runtime references" {
    const bytes = try fixture.build(a);
    defer a.free(bytes);
    const run = try Run.create(bytes, 513, 256);
    // Intentionally do not update or poll after the real terminal receipt.
    try run.submit(1, .{ .set_state = .{ .state = fixture.state_calm } });
    try run.owner.update();
    try run.sfx();
    try run.publish();
    try run.renderTo(1024);
    run.destroy();
}

test "TASK026 repeated compatibility shutdown preserves late real terminal ownership until Render drains" {
    const bytes = try fixture.build(a);
    defer a.free(bytes);
    const run = try Run.create(bytes, 127, 256);
    defer run.destroy();
    try run.submit(1, .{ .set_state = .{ .state = fixture.state_calm } });
    try run.owner.update();
    try run.publish();
    try std.testing.expectEqual(@as(u64, 0), run.renderer.renderFrame());
    try std.testing.expect(run.owner.pending != null);
    try run.owner.beginShutdown();
    const submitted = run.control.next_sequence.load(.acquire);
    try run.owner.beginShutdown();
    try std.testing.expectEqual(submitted, run.control.next_sequence.load(.acquire));
    try std.testing.expectError(error.DrainPending, run.owner.destroyQuiescent());
    try std.testing.expect(run.control.music_runtime == run.owner);
    try std.testing.expect(run.owner.generation != null);
    try std.testing.expect(run.owner.pending != null);
    try std.testing.expect(!run.owner.control_torn_down);
    // Only now does the real shutdown/cancellation cross the production gate.
    // Do not update or poll the owner after this late terminal publication.
    try run.publish();
    try run.renderTo(512);
    try std.testing.expectEqual(@as(usize, 0), run.renderer.activeVoiceCount());
}

test "TASK026 partial compatibility receipt consumption still permits unpolled successor shutdown" {
    const bytes = try fixture.build(a);
    defer a.free(bytes);
    const run = try Run.create(bytes, 256, 256);
    defer run.destroy();
    try run.submit(1, .{ .set_state = .{ .state = fixture.state_calm } });
    try run.owner.update();
    try run.publish();
    try run.renderTo(256);
    try run.owner.update(); // Collect true first phase, without draining UI queue.
    var first_phase: ?music.PhaseReceipt = null;
    for (0..16) |_| {
        const receipt = run.owner.pollReceipt() orelse break;
        if (receipt == .phase_terminal) {
            first_phase = receipt.phase_terminal;
            break;
        }
    }
    try std.testing.expect(first_phase != null);
    try std.testing.expectEqual(.executed, first_phase.?.outcome);
    try std.testing.expectEqual(@as(u64, 128), first_phase.?.effective_frame);
    // The first plan's later receipt and all of the second plan remain unpolled.
    try run.submit(2, .{ .set_state = .{ .state = fixture.state_active } });
    try run.owner.update();
    try run.publish();
    try run.renderTo(5120);
    try std.testing.expect(run.owner.pending != null);
    const pending = run.owner.pending.?;
    const block = try run.control.scheduled.get(pending.block);
    try std.testing.expectEqual(.terminal, block.state.load(.acquire));
    var observer_cursor: u16 = 0;
    const actual = (try run.control.pollPlanPhase(pending.plan, &observer_cursor)).?;
    try std.testing.expectEqualDeep(pending.token, actual.token);
    try std.testing.expectEqual(.executed, actual.outcome);
    try std.testing.expectEqual(@as(u64, 4928), actual.effective_frame);
    // Reading a copied phase with our local cursor does not advance the
    // owner's collection cursor or acknowledge/release its actual block.
    try std.testing.expectEqual(pending.phase_cursor, run.owner.pending.?.phase_cursor);
    try std.testing.expectEqual(pending.receipt_cursor, run.owner.pending.?.receipt_cursor);
    try std.testing.expect(!run.owner.pending.?.effective);
    try std.testing.expect(peak(run.output.items[4928 * 2 ..]) > 0.1);
    // Deferred destroy must collect the actual second terminal and exact leases.
}

test "TASK026 compatibility held lease survives Control teardown and late release finishes without stale handles" {
    const bytes = try fixture.build(a);
    defer a.free(bytes);
    const run = try Run.create(bytes, 256, 256);
    var destroyed = false;
    defer if (!destroyed) run.destroy();
    try run.submit(1, .{ .set_state = .{ .state = fixture.state_calm } });
    try run.owner.update();
    try run.publish();
    try run.renderTo(256);
    const held = try run.owner.acquireSound(run.owner.bankGeneration(), fixture.sound_sfx);
    var released = false;
    defer if (!released) held.release();
    try run.owner.beginShutdown();
    try run.publish();
    try run.renderTo(768);
    try std.testing.expectError(error.DrainPending, run.owner.destroyQuiescent());
    try std.testing.expect(run.owner.control_torn_down);
    try std.testing.expect(run.owner.generation != null);
    try std.testing.expect(run.owner.pending == null and run.owner.active_group == null);
    for (run.owner.group_generation_credits) |credit| try std.testing.expect(credit == null);
    try std.testing.expectEqual(@as(u32, 1), held.owner.referenceCount());
    try std.testing.expect(held.owner.retired.load(.acquire));
    // Retry while genuinely held must preserve the same exact owner/storage.
    try std.testing.expectError(error.DrainPending, run.owner.destroyQuiescent());
    try std.testing.expectEqual(@as(u32, 1), held.owner.referenceCount());
    held.release();
    released = true;
    const report = try run.owner.destroyQuiescent();
    destroyed = true;
    defer run.finishStorage(report);
    try std.testing.expect(run.control.music_runtime == null and run.renderer.music_trace == null);
}

test "TASK026 contradictory renderer rate rejects before any facade attachment" {
    const bytes = try fixture.build(a);
    defer a.free(bytes);
    const control = try audio.ControlRuntime.create(a);
    defer a.destroy(control);
    const renderer = try a.create(audio.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.* = audio.RuntimeRenderer.init(control, 44100);
    try std.testing.expectError(error.UnsupportedCapability, music.MusicRuntime.create(a, control, renderer, bytes, .{}));
    try std.testing.expect(control.music_runtime == null and renderer.music_trace == null);
    try std.testing.expectEqual(@as(u64, 1), control.scheduled.asset_generation);
    try control.destroy();
}

test "TASK026 supersede queued first entry retains no stale audible stem" {
    const bytes = try fixture.build(a);
    defer a.free(bytes);
    const run = try Run.create(bytes, 127, 256);
    defer run.destroy();
    try run.submit(1, .{ .set_state = .{ .state = fixture.state_calm } });
    try run.update();
    try run.submit(2, .{ .set_state = .{ .state = fixture.state_active } });
    try run.update();
    try run.publish();
    try run.renderTo(256);
    try run.update();
    try run.publish();
    try run.renderTo(512);
    try run.update();
    try std.testing.expectEqual(@as(f32, 0), peak(run.output.items[0 .. 384 * 2]));
    try std.testing.expect(@abs(run.output.items[384 * 2]) > 0.08);
    try std.testing.expectEqual(fixture.state_active, (try run.owner.snapshot()).committed_state);
    try std.testing.expectEqual(.cancelled, run.phases.items[0].outcome);
    try std.testing.expectEqual(@as(u64, 384), run.phases.items[1].effective_frame);
}

test "TASK026 same-frame public music and submitPlay share the render authority" {
    const bytes = try fixture.build(a);
    defer a.free(bytes);
    const run = try Run.create(bytes, 127, 1);
    defer run.destroy();
    try run.submit(1, .{ .set_state = .{ .state = fixture.state_calm } });
    try run.update();
    try run.publish();
    try run.renderTo(128);
    try run.sfx();
    try run.publish();
    try run.renderTo(256);
    try run.update();
    try std.testing.expectEqual(@as(f32, 0), peak(run.output.items[0 .. 128 * 2]));
    // submitPlay preserves its historical 128-frame startup ramp: gain is
    // zero at frame128 and exactly 1/128 of target at frame129.
    try std.testing.expectApproxEqAbs(@as(f32, 0.0625 / 128.0), run.output.items[129 * 2] - run.output.items[129 * 2 + 1], 0.000001);
    try std.testing.expect(run.output.items[128 * 2 + 1] > 0.04);
    try std.testing.expectEqual(@as(usize, 3), run.renderer.activeVoiceCount());
    try std.testing.expectEqual(@as(u64, 128), run.phases.items[0].effective_frame);
}

test "TASK026 an external resident sound lease blocks destruction without freeing storage" {
    const bytes = try fixture.build(a);
    defer a.free(bytes);
    const run = try Run.create(bytes, 256, 256);
    const held = try run.owner.acquireSound(run.owner.bankGeneration(), fixture.sound_sfx);
    try run.owner.beginShutdown();
    try run.publish();
    try run.renderTo(512);
    try std.testing.expectError(error.DrainPending, run.owner.destroyQuiescent());
    try std.testing.expectEqual(@as(u32, 1), held.owner.referenceCount());
    held.release();
    run.destroy();
}

test "TASK026 genuinely compiled referenced zero-step fill retains real direct transition behavior" {
    const first = try std.mem.replaceOwned(u8, a, fixture.source, "id=\"early-to-active\"", "id=\"early-to-active\"\nfill=\"early-unused-zero-step\"");
    defer a.free(first);
    const source = try std.mem.replaceOwned(u8, a, first, "id=\"early-path-active\"", "id=\"early-path-active\"\nfill=\"early-unused-zero-step\"");
    defer a.free(source);
    const bytes = try fixture.buildSource(a, source);
    defer a.free(bytes);
    const run = try Run.create(bytes, 256, 256);
    defer run.destroy();
    try run.submit(1, .{ .set_state = .{ .state = fixture.state_calm } });
    try run.update();
    try run.publish();
    try run.renderTo(256);
    try run.update();
    try run.submit(2, .{ .set_state = .{ .state = fixture.state_active } });
    try run.update();
    try run.publish();
    try run.renderTo(5120);
    try run.update();
    try std.testing.expectEqual(fixture.state_active, (try run.owner.snapshot()).committed_state);
    try std.testing.expectEqual(@as(usize, 2), run.phases.items.len);
    try std.testing.expectEqual(.executed, run.phases.items[1].outcome);
    try std.testing.expectEqual(@as(u64, 4928), run.phases.items[1].effective_frame);
    try std.testing.expectEqual(@as(usize, fixture.music_stems), run.renderer.activeVoiceCount());
    try std.testing.expect(peak(run.output.items) > 0.1);
}

test "TASK026 failed pause publication leaves subsequent state requests usable" {
    const bytes = try fixture.build(a);
    defer a.free(bytes);
    for ([_]bool{ false, true }) |late| {
        const run = try Run.create(bytes, 256, 256);
        defer run.destroy();
        try run.submit(1, .{ .set_state = .{ .state = fixture.state_calm } });
        try run.update();
        try run.publish();
        try run.renderTo(256);
        try run.update();
        if (!late) for (0..audio.runtime.normal_command_capacity) |_| try run.control.submitBus(.{ .bus = .sfx, .gain = 1, .ramp_frames = 0 });
        try run.submit(2, .pause);
        if (late) {
            try run.update();
            try run.renderTo(512);
        } else try std.testing.expectError(error.CommandQueueFull, run.update());
        for (0..8) |_| try run.publish();
        try run.renderTo(768);
        try run.update();
        try std.testing.expectEqual(.playing, (try run.owner.snapshot()).state);
        try run.submit(3, .{ .set_state = .{ .state = fixture.state_active } });
        try run.update();
        try run.publish();
        try run.renderTo(5120);
        try run.update();
        try std.testing.expectEqual(fixture.state_active, (try run.owner.snapshot()).committed_state);
    }
}

test "TASK026 rejected ready pause and stop from paused do not poison restart" {
    const bytes = try fixture.build(a);
    defer a.free(bytes);
    const run = try Run.create(bytes, 256, 256);
    defer run.destroy();
    try run.submit(1, .pause);
    try run.update();
    try run.submit(2, .{ .set_state = .{ .state = fixture.state_calm } });
    try run.update();
    try run.publish();
    try run.renderTo(256);
    try run.update();
    try run.submit(3, .pause);
    try run.update();
    try run.publish();
    try run.renderTo(512);
    try run.update();
    try std.testing.expectEqual(.paused, (try run.owner.snapshot()).state);
    try run.submit(4, .{ .stop = .emergency_ramp });
    try run.update();
    try run.publish();
    try run.renderTo(768);
    try run.update();
    try run.submit(5, .{ .set_state = .{ .state = fixture.state_active } });
    try run.update();
    try run.publish();
    try run.renderTo(1024);
    try run.update();
    try std.testing.expectEqual(.playing, (try run.owner.snapshot()).state);
    try std.testing.expectEqual(fixture.state_active, (try run.owner.snapshot()).committed_state);
}

test "TASK026 occupied scheduler constructor rejects before allocation or mutation" {
    const bytes = try fixture.build(a);
    defer a.free(bytes);
    const control = try audio.ControlRuntime.create(a);
    defer {
        control.destroy() catch unreachable;
        a.destroy(control);
    }
    const renderer = try a.create(audio.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.* = audio.RuntimeRenderer.init(control, 48000);
    // Negative attachment fixture only: one legal public bus reservation binds
    // an existing context. It is never submitted/rendered and is not a plan.
    const command: audio.runtime.ScheduledCommand = .{
        .identity = .{ .command_id = 1, .group_id = 1, .phase_order = 0, .execute_frame = 128, .token = .{
            .context = @enumFromInt(777),
            .transport_epoch = @enumFromInt(1),
            .asset_generation = @enumFromInt(1),
            .plan_id = @enumFromInt(1),
            .plan_epoch = @enumFromInt(1),
            .phase_id = @enumFromInt(1),
        } },
        .payload = .{ .bus = .{ .bus = .music, .gain = 1, .ramp_frames = 0 } },
    };
    const block = try control.prepareSchedule(128, 129, &.{command});
    defer {
        std.testing.expectEqual(@as(?audio.runtime.scheduler.Handle, null), control.cancelSchedule(.{ .target = block, .requested_frame = 0 }) catch unreachable) catch unreachable;
        control.releaseSchedule(block) catch unreachable;
    }
    try std.testing.expectError(error.InvalidState, music.MusicRuntime.create(std.testing.failing_allocator, control, renderer, bytes, .{}));
    try std.testing.expectEqual(@as(u64, 777), control.scheduled.context_id);
    try std.testing.expectEqual(@as(u64, 1), control.scheduled.asset_generation);
    try std.testing.expectEqual(@as(u64, 0), renderer.renderFrame());
    try std.testing.expect(control.music_runtime == null and renderer.music_trace == null);
}

test "TASK026 collect closes ingress batch before real Render receipt and preserves new arrivals" {
    const bytes = try fixture.build(a);
    defer a.free(bytes);
    const run = try Run.create(bytes, 256, 256);
    defer run.destroy();
    try run.submit(1, .{ .set_state = .{ .state = fixture.state_calm } });
    try run.update();
    try run.publish();
    const Barrier = struct {
        run: *Run,
        fired: bool = false,
        fn call(raw: *anyopaque, stage: music.MusicRuntime.CollectStage) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (stage != .after_frame_observation or self.fired) return;
            self.fired = true;
            self.run.submit(2, .{ .set_state = .{ .state = fixture.state_active } }) catch unreachable;
            self.run.renderTo(256) catch unreachable;
        }
    };
    var barrier = Barrier{ .run = run };
    run.owner.test_collect_hook = .{ .context = &barrier, .call = Barrier.call };
    try run.update();
    try std.testing.expect(barrier.fired);
    try std.testing.expectEqual(fixture.state_calm, (try run.owner.snapshot()).committed_state);
    try std.testing.expectError(error.IncompleteTrace, run.owner.recordingHeader().validate());
    for (run.owner.replayInputs()) |input| if (input.payload == .request) try std.testing.expect(input.payload.request.request_id != 2);
    try run.update();
    var received = false;
    for (run.owner.replayInputs()) |input| if (input.payload == .request and input.payload.request.request_id == 2) {
        received = true;
        try std.testing.expectEqual(@as(u64, 256), input.position.accepted_control_frame);
    };
    try std.testing.expect(received);
    try run.publish();
    try run.renderTo(5120);
    try run.update();
    try std.testing.expectEqual(fixture.state_active, (try run.owner.snapshot()).committed_state);
}

test "TASK026 terminal arriving after empty phase poll remains owned until real phase is consumed" {
    const bytes = try fixture.build(a);
    defer a.free(bytes);
    const run = try Run.create(bytes, 256, 256);
    defer run.destroy();
    try run.submit(1, .{ .set_state = .{ .state = fixture.state_active } });
    try run.update();
    try run.publish();
    const Barrier = struct {
        run: *Run,
        fired: bool = false,
        fn call(raw: *anyopaque, stage: music.MusicRuntime.CollectStage) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (stage != .after_phase_poll or self.fired) return;
            self.fired = true;
            self.run.renderTo(256) catch unreachable;
        }
    };
    var barrier = Barrier{ .run = run };
    run.owner.test_collect_hook = .{ .context = &barrier, .call = Barrier.call };
    try run.update();
    try std.testing.expect(barrier.fired);
    try std.testing.expect((try run.owner.snapshot()).pending);
    try std.testing.expectError(error.IncompleteTrace, run.owner.recordingHeader().validate());
    try std.testing.expectEqual(@as(usize, 0), run.phases.items.len);
    try std.testing.expectEqual(@as(usize, 2), run.renderer.activeVoiceCount());
    try run.update();
    try std.testing.expectEqual(fixture.state_active, (try run.owner.snapshot()).committed_state);
    try std.testing.expectEqual(@as(usize, 1), run.phases.items.len);
    try std.testing.expectEqual(.executed, run.phases.items[0].outcome);
    try std.testing.expectEqual(@as(u64, 128), run.phases.items[0].effective_frame);
    try std.testing.expect(!(try run.owner.snapshot()).pending);
}

test "TASK026 real in-flight horizon keeps playback but rejects incomplete offline capture" {
    const bytes = try fixture.build(a);
    defer a.free(bytes);
    const run = try Run.create(bytes, 1, 1);
    defer run.destroy();
    const Gate = struct {
        run: *Run,
        fired: bool = false,
        fn call(raw: *anyopaque, stage: audio.runtime.scheduler.GateStage) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (stage != .before_span or self.fired) return;
            self.fired = true;
            std.testing.expectEqual(@as(u64, 0), self.run.renderer.renderFrame()) catch unreachable;
            std.testing.expectEqual(@as(u64, 1), self.run.control.scheduled.commit_horizon.load(.acquire)) catch unreachable;
            self.run.submit(1, .{ .set_state = .{ .state = fixture.state_active } }) catch unreachable;
            self.run.update() catch unreachable;
            self.run.publish() catch unreachable;
        }
    };
    var gate = Gate{ .run = run };
    run.control.scheduled.test_hook = .{ .context = &gate, .call = Gate.call };
    try run.renderTo(1);
    run.control.scheduled.test_hook = null;
    try std.testing.expect(gate.fired);
    try std.testing.expect(!run.owner.recordingHeader().complete);
    try std.testing.expectError(error.IncompleteTrace, run.owner.validateReplayHeader(run.owner.recordingHeader()));
    var storage: [256]u8 = undefined;
    try std.testing.expectError(error.IncompleteTrace, trace.encode(trace.Input, &storage, run.owner.recordingHeader(), run.owner.replayInputs()));
    try run.renderTo(256);
    try run.update();
    try std.testing.expectEqual(fixture.state_active, (try run.owner.snapshot()).committed_state);
    try std.testing.expectEqual(@as(usize, 1), run.phases.items.len);
    try std.testing.expectEqual(@as(u64, 129), run.phases.items[0].effective_frame);
    try std.testing.expect(peak(run.output.items) > 0.01);
}

test "TASK026 renderer call observation fails closed at exhaustion and covers invalid exits" {
    const bytes = try fixture.build(a);
    defer a.free(bytes);
    const run = try Run.create(bytes, 256, 256);
    defer run.destroy();
    var untouched: [2]f32 = .{ 1, 1 };
    run.renderer.render(&untouched, 0, 2);
    try std.testing.expectEqual(@as(u64, 2), run.renderer.callObservation().sequence);
    try std.testing.expect(!run.renderer.callObservation().exhausted);
    try std.testing.expectEqual(@as(u64, 0), run.renderer.renderFrame());
    // Force only the diagnostic counter boundary, never a plan or render fact.
    run.renderer.call_sequence.store(std.math.maxInt(u64) - 1, .release);
    try run.submit(1, .{ .set_state = .{ .state = fixture.state_active } });
    try run.update();
    try run.publish();
    try run.renderTo(256);
    try std.testing.expect(run.renderer.callObservation().exhausted);
    try std.testing.expectEqual(std.math.maxInt(u64) - 1, run.renderer.callObservation().sequence);
    try std.testing.expectError(error.IncompleteTrace, run.owner.recordingHeader().validate());
    try run.update();
    try std.testing.expectEqual(fixture.state_active, (try run.owner.snapshot()).committed_state);
    try std.testing.expect(peak(run.output.items) > 0.01);
    try run.renderTo(512);
    try std.testing.expectEqual(std.math.maxInt(u64) - 1, run.renderer.callObservation().sequence);
}

test "TASK026 recording exports only collected prefix and quiescent collection restores eligibility" {
    const bytes = try fixture.build(a);
    defer a.free(bytes);
    const run = try Run.create(bytes, 256, 256);
    defer run.destroy();
    try run.submit(1, .{ .set_state = .{ .state = fixture.state_active } });
    try run.update();
    try run.publish();
    try std.testing.expect(run.owner.recordingHeader().complete);
    try run.renderTo(256);
    try std.testing.expect(run.renderer.callObservation().sequence & 1 == 0);
    try std.testing.expectError(error.IncompleteTrace, run.owner.recordingHeader().validate());
    try run.update();
    try std.testing.expect(run.owner.recordingHeader().complete);
    const canonical = try encode(trace.ScheduleEntry, run, run.owner.scheduleRecords());
    defer a.free(canonical);
    try std.testing.expect(canonical.len > 0);
    try run.renderTo(512);
    try std.testing.expectError(error.IncompleteTrace, run.owner.recordingHeader().validate());
    try run.update();
    try std.testing.expect(run.owner.recordingHeader().complete);
}

test "TASK026 runtime construction and real scenario run on actual512KiB owning Control and Render worker" {
    const bytes = try fixture.build(a);
    defer a.free(bytes);
    // Only source/media compilation occurs on the host. Runtime construction,
    // execution and destruction all belong to this same actual 512 KiB worker.
    // This explicitly includes runtime-constructor stack usage, unlike the old
    // cross-thread post-construction test that failed its ownership contract.
    const Worker = struct {
        bytes: []const u8,
        failure: ?anyerror = null,
        fn execute(self: *@This()) void {
            self.check() catch |err| {
                std.debug.print("TASK026 owning512KiB worker error={s}\n", .{@errorName(err)});
                self.failure = err;
            };
        }
        fn check(self: *@This()) !void {
            const run = try Run.create(self.bytes, 256, 256);
            defer run.destroy();
            try scenario(run, true, true);
            try std.testing.expectEqual(@as(usize, 4), run.phases.items.len);
            for (run.phases.items, [_]u64{ 128, 4928, 6272, 8320 }) |phase, expected| try std.testing.expectEqual(expected, phase.effective_frame);
            try std.testing.expect(run.owner.recordingHeader().complete);
            const encoded = try encode(trace.ScheduleEntry, run, run.owner.scheduleRecords());
            defer a.free(encoded);
            var expected: [32]u8 = undefined;
            _ = try std.fmt.hexToBytes(&expected, "513dc375f519a27652165cb7267c0c9e9da99ff3fd9bd7259293d9a2ea44c0a4");
            try std.testing.expectEqualSlices(u8, &expected, &trace.replay.hashPcm(encoded));
            try std.testing.expect(peak(run.output.items) > 0.1);
            std.debug.print("TASK026 worker_stack_bytes=524288 includes_runtime_construction=true owner_bytes={d} decision_scratch_bytes={d} planner_scratch_bytes={d}\n", .{ @sizeOf(music.MusicRuntime), 512 * @sizeOf(trace.ScheduleRecord), 64 * @sizeOf(trace.ScheduleEntry) });
        }
    };
    var worker = Worker{ .bytes = bytes };
    const thread = try std.Thread.spawn(.{ .stack_size = 512 * 1024 }, Worker.execute, .{&worker});
    thread.join();
    if (worker.failure) |err| return err;
}

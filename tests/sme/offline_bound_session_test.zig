//! Bound software route prerequisite only: not rebind, native or stress qualification.
const std = @import("std");
const audio = @import("bugu_audio");
const rt = audio.runtime;
const device = audio.device;
const music = audio.music;
const source = @import("sme-runtime-v1-fixture").source;
const t = std.testing;
const a = t.allocator;
const Session = device.BoundOfflineSession;
const config: music.MusicRuntimeConfigV1 = .{ .kind = .offline, .control_driver = .integrated, .quantum_frames = 256 };

const Fixture = struct {
    control: *audio.ControlRuntime,
    session: *Session,
    owner: ?*music.MusicRuntime = null,
    bank: ?music.MusicBankRefV1 = null,

    fn create() !*Fixture {
        const self = try a.create(Fixture);
        errdefer a.destroy(self);
        const control = try audio.ControlRuntime.create(a);
        errdefer a.destroy(control);
        errdefer control.destroy() catch @panic("unbound fixture cleanup failed");
        const session = try Session.create(a, control, 48000, audio.runtime.channel_layout.stereo, 256);
        self.* = .{ .control = control, .session = session };
        return self;
    }
    fn attach(self: *Fixture, allocator: std.mem.Allocator) !void {
        self.owner = try music.MusicRuntime.createV1(allocator, self.control, self.session.renderer(), config);
    }
    fn pump(self: *Fixture) !void {
        _ = try self.control.controlTickV1(rt.max_control_drain);
    }
    fn load(self: *Fixture) !void {
        const bytes = try source.build(a);
        defer a.free(bytes);
        const ticket = try self.owner.?.loadBank(bytes);
        try t.expect(try self.owner.?.workerOneV1());
        const status = try self.owner.?.pollLoad(ticket);
        try t.expect(status == .ready);
        self.bank = status.ready.bank;
        try self.owner.?.acknowledgeLoad(ticket);
    }
    fn start(self: *Fixture) !void {
        const ticket = try self.owner.?.start(self.bank.?, source.state_calm);
        try self.pump();
        var output: [512]f32 = undefined;
        try self.session.renderInto(&output, 256);
        try self.pump();
        var accepted: usize = 0;
        var executed: usize = 0;
        while (try self.owner.?.pollReceiptV1()) |receipt| {
            try t.expectEqual(ticket, receipt.ticket);
            if (receipt.event == .accepted) accepted += 1 else {
                try t.expect(receipt.event.terminal == .executed);
                try t.expectEqual(.executed, receipt.event.terminal.executed.outcome);
                executed += 1;
            }
        }
        try t.expectEqual(@as(usize, 1), accepted);
        try t.expectEqual(@as(usize, 1), executed);
        try t.expectEqual(source.state_calm, (try self.owner.?.snapshotV1()).committed_state);
        var audible = false;
        for (output) |sample| {
            try t.expect(std.math.isFinite(sample));
            audible = audible or sample != 0;
        }
        try t.expect(audible);
    }
    fn destroy(self: *Fixture) !void {
        if (self.owner) |owner| {
            try owner.shutdown();
            for (0..10) |_| try self.pump();
            var output: [1024]f32 = undefined;
            try self.session.renderInto(&output, 512);
            for (0..2) |_| try self.pump();
            const report = try owner.destroyQuiescent();
            self.owner = null;
            try t.expectEqual(@as(u64, 0), report.sample_leases);
            try t.expectEqual(@as(u64, 0), report.live_instances);
        }
        try self.session.close();
        a.destroy(self.control);
        a.destroy(self);
    }
};
fn cleanup(f: *Fixture) void {
    f.destroy() catch @panic("bound fixture actual cleanup failed");
}
fn unchanged(f: *Fixture, before: device.RuntimeAccounting, call: rt.RuntimeRenderer.CallObservation, frame: u64) !void {
    try t.expectEqualDeep(before, try f.session.accountingSnapshot());
    try t.expectEqualDeep(call, f.session.renderer().callObservation());
    try t.expectEqual(frame, f.session.renderer().renderFrame());
}

test "bound factory OOM never publishes a renderer and never-attached close destroys real Control" {
    var succeeded = false;
    for (0..16) |index| {
        const control = try audio.ControlRuntime.create(a);
        defer a.destroy(control);
        var failing = t.FailingAllocator.init(a, .{ .fail_index = index });
        const session = Session.create(failing.allocator(), control, 48000, audio.runtime.channel_layout.stereo, 256) catch |err| {
            try t.expectEqual(error.OutOfMemory, err);
            try t.expect(control.rendererSampleRate() == null and control.music_runtime == null);
            try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            try control.destroy();
            continue;
        };
        try session.close();
        try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        succeeded = true;
        break;
    }
    try t.expect(succeeded);
}

test "bound ordinary resident owner executes actual PCM and cannot close while Music remains attached" {
    const f = try Fixture.create();
    defer cleanup(f);
    try f.attach(a);
    try t.expectError(error.DrainPending, f.session.close());
    try f.load();
    try f.start();
    try t.expectError(error.DrainPending, f.session.close());
    const value = try f.session.accountingSnapshot();
    try t.expect(value.generated_frames > 0 and value.submitted_frames > 0);
    try t.expectEqual(@as(u64, 0), value.flushed_frames);
}

test "bound pending255 is actually consumed without generation flush or epoch change before boundary" {
    const f = try Fixture.create();
    defer cleanup(f);
    try f.attach(a);
    try f.load();
    const ticket = try f.owner.?.start(f.bank.?, source.state_calm);
    try f.pump();
    var first: [2]f32 = undefined;
    try f.session.renderInto(&first, 1);
    const before = try f.session.accountingSnapshot();
    try t.expectEqual(@as(u64, 255), before.pending_frames);
    try t.expectError(error.PendingPcm, f.session.acquireBoundary());
    // The constructor handshake is public only for cross-module wiring, not a
    // supported reinitialization route. A real pending tail must survive it.
    try t.expectError(error.InvalidState, f.session.initializeAdapterOwned(f.session.renderer()));
    try t.expectEqualDeep(before, try f.session.accountingSnapshot());
    var tail: [510]f32 = undefined;
    try f.session.renderInto(&tail, 255);
    var audible = false;
    for (tail) |sample| {
        try t.expect(std.math.isFinite(sample));
        audible = audible or sample != 0;
    }
    try t.expect(audible);
    try f.pump();
    var accepted: usize = 0;
    var executed: usize = 0;
    while (try f.owner.?.pollReceiptV1()) |receipt| {
        try t.expectEqual(ticket, receipt.ticket);
        if (receipt.event == .accepted) accepted += 1 else {
            try t.expect(receipt.event.terminal == .executed);
            try t.expectEqual(.executed, receipt.event.terminal.executed.outcome);
            executed += 1;
        }
    }
    try t.expectEqual(@as(usize, 1), accepted);
    try t.expectEqual(@as(usize, 1), executed);
    try t.expectEqual(source.state_calm, (try f.owner.?.snapshotV1()).committed_state);
    const after = try f.session.accountingSnapshot();
    try t.expectEqual(before.generated_frames, after.generated_frames);
    try t.expectEqual(before.submitted_frames + 255, after.submitted_frames);
    try t.expectEqual(before.device_epoch, after.device_epoch);
    try t.expectEqual(@as(u64, 0), after.pending_frames);
    try t.expectEqual(@as(u64, 0), after.flushed_frames);
    const token = try f.session.acquireBoundary();
    const observation = try f.session.validateBoundary(token);
    try t.expectEqualDeep(after, observation.accounting);
    try t.expect(!observation.hardware_tail_known);
    try f.session.releaseBoundary(token);
}

test "copied renderer and foreign checked adapter routes reject before output accounting or sequence changes" {
    const f = try Fixture.create();
    defer cleanup(f);
    const renderer = f.session.renderer();
    const copied = try a.create(audio.RuntimeRenderer);
    defer a.destroy(copied);
    @memcpy(std.mem.asBytes(copied), std.mem.asBytes(renderer));
    const foreign = try a.create(device.RuntimeFixedQuantumAdapter);
    defer a.destroy(foreign);
    try foreign.initInPlace(renderer, 256, 2);
    const copied_adapter = try a.create(device.RuntimeFixedQuantumAdapter);
    defer a.destroy(copied_adapter);
    try copied_adapter.initInPlace(copied, 256, 2);
    const negotiated = try device.NegotiatedOutput.prepare(.{}, &.{ .fl, .fr }, &.{ .fl, .fr });
    const scratch = try a.create([device.max_pending_samples]f32);
    defer a.destroy(scratch);
    const before = try f.session.accountingSnapshot();
    const call = renderer.callObservation();
    const frame = renderer.renderFrame();
    const foreign_before = foreign.accounting();
    const copied_before = copied_adapter.accounting();
    var pcm: [2]f32 = .{ 13, 29 };
    for ([_]*audio.RuntimeRenderer{ renderer, copied }) |entry| {
        try t.expectError(error.InvalidState, entry.renderChecked(&pcm, 1, 2));
        try t.expectError(error.InvalidState, entry.renderChecked(pcm[0..0], 0, 2));
        try t.expectError(error.InvalidState, entry.registerDeviceCallbacks());
    }
    for ([_]*device.RuntimeFixedQuantumAdapter{ foreign, copied_adapter }) |entry| {
        try t.expectError(error.InvalidState, entry.renderChecked(&pcm, 1));
        try t.expectError(error.InvalidState, entry.renderChecked(pcm[0..0], 0));
        try t.expectError(error.InvalidState, negotiated.render(entry, scratch, &pcm, 1));
        try t.expectError(error.InvalidState, negotiated.render(entry, scratch, pcm[0..0], 0));
    }
    try t.expectEqualSlices(f32, &.{ 13, 29 }, &pcm);
    try t.expectEqualDeep(foreign_before, foreign.accounting());
    try t.expectEqualDeep(copied_before, copied_adapter.accounting());
    try unchanged(f, before, call, frame);
}

test "existing frame-zero renderer and real legacy pending route cannot be taken over" {
    const control = try audio.ControlRuntime.create(a);
    defer a.destroy(control);
    defer control.destroy() catch unreachable;
    const renderer = try a.create(audio.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.initInPlace(control, 48000);
    var counted = t.FailingAllocator.init(a, .{});
    try t.expectError(error.InvalidState, Session.create(counted.allocator(), control, 48000, audio.runtime.channel_layout.stereo, 256));
    try t.expectEqual(counted.allocated_bytes, counted.freed_bytes);
    const adapter = try a.create(device.RuntimeFixedQuantumAdapter);
    defer a.destroy(adapter);
    try adapter.initInPlace(renderer, 256, 2);
    var one: [2]f32 = undefined;
    try adapter.renderChecked(&one, 1);
    const before = adapter.accounting();
    try t.expectEqual(@as(u64, 255), before.pending_frames);
    try t.expectError(error.InvalidState, Session.create(counted.allocator(), control, 48000, audio.runtime.channel_layout.stereo, 256));
    try t.expectEqualDeep(before, adapter.accounting());
    try t.expectEqual(counted.allocated_bytes, counted.freed_bytes);
    var tail: [510]f32 = undefined;
    try adapter.renderChecked(&tail, 255);
    try t.expectEqual(@as(u64, 0), adapter.accounting().pending_frames);
}

test "bound second renderer is rejected and closed tombstone rejects retained copies without UAF" {
    const control = try audio.ControlRuntime.create(a);
    defer a.destroy(control);
    const session = try Session.create(a, control, 48000, audio.runtime.channel_layout.stereo, 256);
    var live = true;
    defer if (live) session.close() catch unreachable;
    const extra = try a.create(audio.RuntimeRenderer);
    defer a.destroy(extra);
    try t.expectError(error.InvalidState, extra.initWithLayoutInPlace(control, 48000, audio.runtime.channel_layout.stereo));
    try t.expectError(error.InvalidState, Session.create(a, control, 48000, audio.runtime.channel_layout.stereo, 256));
    @memcpy(std.mem.asBytes(extra), std.mem.asBytes(session.renderer()));
    try session.close();
    live = false;
    // No access to session or its borrowed renderer after close. The independent
    // copy and Control are still allocated; shared authority is closed.
    var pcm: [2]f32 = .{ 19, 23 };
    try t.expectError(error.InvalidState, extra.renderChecked(&pcm, 1, 2));
    try t.expectError(error.InvalidState, extra.registerDeviceCallbacks());
    try t.expectEqualSlices(f32, &.{ 19, 23 }, &pcm);
    try t.expectError(error.InvalidState, Session.create(a, control, 48000, audio.runtime.channel_layout.stereo, 256));
}

test "Music constructor OOM never attaches; each failed owner leaves session genuinely closable" {
    var succeeded = false;
    for (0..16) |index| {
        const f = try Fixture.create();
        var live = true;
        var failing = t.FailingAllocator.init(a, .{ .fail_index = index });
        defer if (live) {
            failing.fail_index = std.math.maxInt(usize);
            failing.resize_fail_index = std.math.maxInt(usize);
            cleanup(f);
        };
        f.attach(failing.allocator()) catch |err| {
            failing.fail_index = std.math.maxInt(usize);
            failing.resize_fail_index = std.math.maxInt(usize);
            try t.expectEqual(error.OutOfMemory, err);
            try t.expect(f.owner == null and f.control.music_runtime == null and f.session.renderer().music_trace == null);
            try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
            try f.destroy();
            live = false;
            continue;
        };
        // The fault is scoped to constructor allocation only, never cleanup.
        failing.fail_index = std.math.maxInt(usize);
        failing.resize_fail_index = std.math.maxInt(usize);
        try t.expectError(error.DrainPending, f.session.close());
        try f.destroy();
        live = false;
        try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        succeeded = true;
        break;
    }
    try t.expect(succeeded);
}

const HeldProbe = struct {
    session: *Session,
    render_rejected: bool = false,
    first_loss: bool = false,
    coalesced: bool = false,
    fn run(self: *@This()) void {
        var output: [2]f32 = .{ 7, 11 };
        self.session.renderInto(&output, 1) catch |err| {
            self.render_rejected = err == error.OfflineBackendBusy and output[0] == 7 and output[1] == 11;
        };
        self.first_loss = self.session.signalLost();
        self.coalesced = !self.session.signalLost();
    }
};
test "actual held session token rejects foreign stale entries and preserves cross-thread loss through release" {
    const f = try Fixture.create();
    defer cleanup(f);
    const other = try Fixture.create();
    defer cleanup(other);
    const token = try f.session.acquireBoundary();
    var held = true;
    defer if (held) f.session.releaseBoundary(token) catch unreachable;
    const before = try f.session.validateBoundary(token);
    try t.expectError(error.InvalidBoundary, other.session.validateBoundary(token));
    try t.expectError(error.InvalidBoundary, other.session.releaseBoundary(token));
    var probe: HeldProbe = .{ .session = f.session };
    const thread = try std.Thread.spawn(.{}, HeldProbe.run, .{&probe});
    thread.join(); // Actual borrower completion precedes any result read or close.
    try t.expect(probe.render_rejected and probe.first_loss and probe.coalesced);
    try t.expectError(error.DeviceUnavailable, f.session.validateBoundary(token));
    try f.session.releaseBoundary(token);
    held = false;
    try t.expectError(error.InvalidBoundary, f.session.releaseBoundary(token));
    try t.expectError(error.DeviceUnavailable, f.session.acquireBoundary());
    try f.session.serviceDeviceLoss(.restart_at_bar);
    const first_epoch = (try f.session.accountingSnapshot()).device_epoch;
    try t.expectEqual(before.accounting.device_epoch + 1, first_epoch);
    try f.session.reopen(first_epoch);
    const next = try f.session.acquireBoundary();
    var next_held = true;
    defer if (next_held) f.session.releaseBoundary(next) catch unreachable;
    try t.expectError(error.InvalidBoundary, f.session.validateBoundary(token));
    try t.expectError(error.OfflineBackendBusy, f.session.notifyLost());
    try t.expect(!f.session.signalLost());
    try t.expectError(error.DeviceUnavailable, f.session.validateBoundary(next));
    try f.session.releaseBoundary(next);
    next_held = false;
    try f.session.serviceDeviceLoss(.restart_at_bar);
    const second_epoch = (try f.session.accountingSnapshot()).device_epoch;
    try t.expectEqual(first_epoch + 1, second_epoch);
    try f.session.reopen(second_epoch);
    const final = try f.session.acquireBoundary();
    try f.session.releaseBoundary(final);
    // No Music owner in this test: no synthetic Music ack or recovery claim.
}

test "standalone SFX close must wait for actual pending consumption shutdown and Control drain" {
    const f = try Fixture.create();
    const owner = a.create(rt.SampleOwner) catch |err| {
        cleanup(f);
        return err;
    };
    const samples = [_]f32{0.125} ** 1024;
    owner.* = rt.SampleOwner.init(&samples) catch |err| {
        a.destroy(owner);
        cleanup(f);
        return err;
    };
    var fixture_live = true;
    defer if (fixture_live) cleanupStandalone(f, owner);
    const instance = try f.control.reserveInstance();
    try f.control.submitPlay(.{ .instance = instance, .owner = owner, .params = .{ .loop = true, .bus = .sfx, .gain = 1, .lowpass_hz = 24000, .pan = -1 } });
    _ = try f.control.controlTick(rt.max_control_drain);
    var one: [2]f32 = undefined;
    try f.session.renderInto(&one, 1);
    const before = try f.session.accountingSnapshot();
    try t.expectError(error.PendingPcm, f.session.close());
    try t.expectEqualDeep(before, try f.session.accountingSnapshot());
    var tail: [510]f32 = undefined;
    try f.session.renderInto(&tail, 255);
    try t.expectError(error.DrainPending, f.session.close());
    try f.control.submitShutdown();
    _ = try f.control.controlTick(rt.max_control_drain);
    var output: [512]f32 = undefined;
    try f.session.renderInto(&output, 256);
    _ = try f.control.controlTick(rt.max_control_drain);
    owner.retire();
    // Actual close performs Control.destroy and releases retained snapshot pins.
    try f.destroy();
    fixture_live = false;
    try t.expect(owner.canDestroy());
    a.destroy(owner);
}

fn cleanupStandalone(f: *Fixture, owner: *rt.SampleOwner) void {
    f.control.submitShutdown() catch unreachable;
    _ = f.control.controlTick(rt.max_control_drain) catch unreachable;
    // A failed assertion must not free a still-leased sample owner. Consume any
    // genuine pending output first, then execute the queued shutdown quantum.
    const accounting = f.session.accountingSnapshot() catch unreachable;
    var pcm: [512]f32 = undefined;
    if (accounting.pending_frames != 0) {
        const frames: u32 = @intCast(accounting.pending_frames);
        f.session.renderInto(pcm[0 .. frames * 2], frames) catch unreachable;
    }
    f.session.renderInto(&pcm, 256) catch unreachable;
    _ = f.control.controlTick(rt.max_control_drain) catch unreachable;
    owner.retire();
    f.destroy() catch @panic("standalone session cleanup incomplete");
    t.expect(owner.canDestroy()) catch @panic("standalone sample lease retained");
    a.destroy(owner);
}

test "direct shutdown with a genuine canonical quiescence token still cannot bypass bound adapter accounting" {
    const f = try Fixture.create();
    defer cleanup(f);
    const renderer = f.session.renderer();
    const before = try f.session.accountingSnapshot();
    const call = renderer.callObservation();
    const frame = renderer.renderFrame();
    const token = try renderer.acquireDeviceQuiescence();
    var held = true;
    defer if (held) renderer.releaseDeviceQuiescence(token) catch unreachable;
    var pcm: [2]f32 = .{ 31, 37 };
    try t.expectError(error.InvalidState, renderer.renderShutdownQuiescent(token, &pcm, 1, 2));
    try t.expectEqualSlices(f32, &.{ 31, 37 }, &pcm);
    try renderer.releaseDeviceQuiescence(token);
    held = false;
    try unchanged(f, before, call, frame);
}

test "invalid bound factory arguments reject before allocation or initial binding publication" {
    const control = try audio.ControlRuntime.create(a);
    defer a.destroy(control);
    defer control.destroy() catch unreachable;
    var failing = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    try t.expectError(error.InvalidArgument, Session.create(failing.allocator(), control, 0, audio.runtime.channel_layout.stereo, 256));
    try t.expectError(error.InvalidArgument, Session.create(failing.allocator(), control, 48000, audio.runtime.channel_layout.stereo, 0));
    try t.expectError(error.InvalidArgument, Session.create(failing.allocator(), control, 48000, audio.runtime.channel_layout.stereo, device.max_quantum_frames + 1));
    try t.expect(!failing.has_induced_failure);
    try t.expect(control.rendererSampleRate() == null and control.music_runtime == null);
}

const ConstructorBarrier = struct {
    entered: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
    fn hook(raw: *anyopaque, stage: rt.VoiceBindingStage) void {
        if (stage != .renderer_claimed) return;
        const self: *@This() = @ptrCast(@alignCast(raw));
        self.entered.store(true, .release);
        while (!self.release.load(.acquire)) std.Thread.yield() catch {};
    }
};
const ConstructorWorker = struct {
    control: *audio.ControlRuntime,
    session: ?*Session = null,
    failure: ?anyerror = null,
    fn run(self: *@This()) void {
        self.session = Session.create(a, self.control, 48000, audio.runtime.channel_layout.stereo, 256) catch |err| {
            self.failure = err;
            return;
        };
    }
};
test "actual constructor critical-section contention cannot publish a second canonical session" {
    const control = try audio.ControlRuntime.create(a);
    defer a.destroy(control);
    var barrier: ConstructorBarrier = .{};
    control.voice_binding_test_hook = .{ .context = &barrier, .call = ConstructorBarrier.hook };
    var worker: ConstructorWorker = .{ .control = control };
    defer {
        control.voice_binding_test_hook = null;
        if (worker.session) |session| session.close() catch unreachable else control.destroy() catch unreachable;
    }
    const thread = try std.Thread.spawn(.{}, ConstructorWorker.run, .{&worker});
    {
        defer {
            barrier.release.store(true, .release);
            thread.join();
        }
        var attempts: usize = 0;
        while (!barrier.entered.load(.acquire) and attempts < 1_000_000) : (attempts += 1) std.Thread.yield() catch {};
        try t.expect(barrier.entered.load(.acquire));
        try t.expectError(error.ConcurrentControl, Session.create(a, control, 48000, audio.runtime.channel_layout.stereo, 256));
        try t.expect(control.rendererSampleRate() == null);
    }
    try t.expect(worker.failure == null and worker.session != null);
    try t.expectEqual(@as(?u32, 48000), control.rendererSampleRate());
    const token = try worker.session.?.acquireBoundary();
    try worker.session.?.releaseBoundary(token);
}

test "all allocating and file facade wrappers reject held route before allocation header or truncation" {
    const f = try Fixture.create();
    defer cleanup(f);
    const token = try f.session.acquireBoundary();
    var held = true;
    defer if (held) f.session.releaseBoundary(token) catch unreachable;
    var failing = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    try t.expectError(error.OfflineBackendBusy, f.session.renderFrames(failing.allocator(), 256));
    try t.expectError(error.OfflineBackendBusy, f.session.renderPcm(failing.allocator(), 256));
    try t.expect(!failing.has_induced_failure);
    var buffer: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try t.expectError(error.OfflineBackendBusy, f.session.renderWav(&writer, 256));
    try t.expectEqual(@as(usize, 0), writer.buffered().len);
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    try dir.dir.writeFile(t.io, .{ .sub_path = "preserve.wav", .data = "unchanged" });
    const path = try dir.dir.realPathFileAlloc(t.io, "preserve.wav", a);
    defer a.free(path);
    try t.expectError(error.OfflineBackendBusy, f.session.renderWavFile(t.io, path, 1));
    const bytes = try dir.dir.readFileAlloc(t.io, "preserve.wav", a, .limited(128));
    defer a.free(bytes);
    try t.expectEqualStrings("unchanged", bytes);
    try t.expectError(error.OfflineBackendBusy, f.session.serviceDeviceLoss(.restart_at_bar));
    try t.expectError(error.OfflineBackendBusy, f.session.reopen(1));
    try t.expectError(error.OfflineBackendBusy, f.session.drainShutdown());
    try t.expectError(error.OfflineBackendBusy, f.session.accountingSnapshot());
    try t.expectError(error.OfflineBackendBusy, f.session.close());
    try f.session.releaseBoundary(token);
    held = false;
    try t.expectError(error.OutOfMemory, f.session.renderFrames(failing.allocator(), 256));
    var wrong: [1]f32 = .{43};
    try t.expectError(error.InvalidArgument, f.session.renderInto(&wrong, 1));
    try t.expectEqual(@as(f32, 43), wrong[0]);
    const retry = try f.session.acquireBoundary();
    try f.session.releaseBoundary(retry);
}

test "public bound-owned render and leave helpers cannot render or release an ordinary unbound route" {
    const control = try audio.ControlRuntime.create(a);
    defer a.destroy(control);
    defer control.destroy() catch unreachable;
    const renderer = try a.create(audio.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.initInPlace(control, 48000);
    const adapter = try a.create(device.RuntimeFixedQuantumAdapter);
    defer a.destroy(adapter);
    try adapter.initInPlace(renderer, 256, 2);
    const before = adapter.accounting();
    const access = renderer.device_access.load(.acquire);
    const call = renderer.callObservation();
    const frame = renderer.renderFrame();
    var pcm: [2]f32 = .{ 47, 53 };
    try t.expectError(error.InvalidState, renderer.renderBoundAdapterOwned(adapter, &pcm, 1, 2));
    try t.expectError(error.InvalidState, renderer.renderBoundAdapterOwned(adapter, pcm[0..0], 0, 2));
    try t.expectError(error.InvalidState, renderer.leaveBoundAdapterRender(adapter));
    try t.expectEqualSlices(f32, &.{ 47, 53 }, &pcm);
    try t.expectEqualDeep(before, adapter.accounting());
    try t.expectEqual(access, renderer.device_access.load(.acquire));
    try t.expectEqualDeep(call, renderer.callObservation());
    try t.expectEqual(frame, renderer.renderFrame());
    // A genuine acquired state2 must also remain owned after the invalid leave.
    const token = try renderer.acquireDeviceQuiescence();
    defer renderer.releaseDeviceQuiescence(token) catch unreachable;
    const held_access = renderer.device_access.load(.acquire);
    try t.expectError(error.InvalidState, renderer.leaveBoundAdapterRender(adapter));
    try t.expectError(error.InvalidState, renderer.renderBoundAdapterOwned(adapter, &pcm, 1, 2));
    try t.expectEqual(held_access, renderer.device_access.load(.acquire));
    try renderer.validateDeviceQuiescence(token);
    try t.expectEqualSlices(f32, &.{ 47, 53 }, &pcm);
    try t.expectEqualDeep(before, adapter.accounting());
}

fn expectDetachedBridge(bridge: anytype) !void {
    try t.expect(bridge.owner == null);
    try t.expect(bridge.closed.load(.acquire));
    try t.expectEqual(@as(u64, 0), bridge.incarnation.load(.acquire));
    try t.expectEqual(@as(u64, 0), bridge.generation.load(.acquire));
    try t.expectEqual(@as(u64, 0), bridge.read_cursor.load(.acquire));
    try t.expectEqual(@as(u64, 0), bridge.write_cursor.load(.acquire));
}

test "bound route rejects all direct-only causal observer attachment before bridge or peer mutation" {
    const f = try Fixture.create();
    defer cleanup(f);
    try f.attach(a);
    try f.load();
    const renderer = f.session.renderer();
    const frontier = try a.create(rt.control_frontier_witness.Bridge);
    defer {
        expectDetachedBridge(frontier) catch @panic("unexpected observer attachment retains Bridge custody");
        a.destroy(frontier);
    }
    frontier.* = .{};
    const acceptance = try a.create(rt.stream_acceptance_witness.Bridge);
    defer {
        expectDetachedBridge(acceptance) catch @panic("unexpected observer attachment retains Bridge custody");
        a.destroy(acceptance);
    }
    acceptance.* = .{};
    const render = try a.create(rt.render_causal_witness.Bridge);
    defer {
        expectDetachedBridge(render) catch @panic("unexpected observer attachment retains Bridge custody");
        a.destroy(render);
    }
    render.* = .{};
    const readiness = try a.create(rt.readiness_witness.Bridge);
    defer {
        expectDetachedBridge(readiness) catch @panic("unexpected observer attachment retains Bridge custody");
        a.destroy(readiness);
    }
    readiness.* = .{};
    const interval: u64 = 26261027;
    const before = try f.session.accountingSnapshot();
    const call = renderer.callObservation();
    const frame = renderer.renderFrame();
    const frontier_identity = f.control.control_frontier_owner_identity;
    const acceptance_identity = f.control.stream_acceptance_owner_identity;
    const token = try renderer.acquireDeviceQuiescence();
    var held = true;
    defer if (held) renderer.releaseDeviceQuiescence(token) catch unreachable;
    // The Bridges are genuine initialized objects and the ordinary resident
    // owner and quiescence token are real. UnsupportedCapability must win before
    // absent direct-only peers/services can produce incidental InvalidState.
    // Do not fabricate an impossible already-attached peer on a bound route.
    try t.expectError(error.UnsupportedCapability, f.control.attachControlFrontierWitness(frontier, interval));
    try t.expectError(error.UnsupportedCapability, f.control.attachStreamAcceptanceWitness(acceptance, interval));
    try t.expectError(error.UnsupportedCapability, renderer.attachRenderCausalWitness(render, token, interval));
    try t.expectError(error.UnsupportedCapability, f.control.attachReadinessWitness(readiness, renderer, token, interval));
    try expectDetachedBridge(frontier);
    try expectDetachedBridge(acceptance);
    try expectDetachedBridge(render);
    try expectDetachedBridge(readiness);
    try t.expect(f.control.control_frontier_binding == null and f.control.stream_acceptance_binding == null and f.control.readiness_binding == null);
    try t.expect(renderer.render_causal_binding == null and !f.control.render_causal_attached);
    try t.expectEqual(frontier_identity, f.control.control_frontier_owner_identity);
    try t.expectEqual(acceptance_identity, f.control.stream_acceptance_owner_identity);
    try t.expect(readiness.frontier_peer == null and readiness.acceptance_peer == null);
    try renderer.validateDeviceQuiescence(token);
    try renderer.releaseDeviceQuiescence(token);
    held = false;
    try unchanged(f, before, call, frame);
    try f.start(); // Failed observer attachment leaves the supported route usable.
}

fn finishLostMusicFixture(f: *Fixture) !void {
    if (!(try f.session.lossStatus()).lost) return f.destroy();
    if (f.owner) |owner| {
        try owner.shutdown();
        for (0..16) |_| {
            f.pump() catch |err| {
                if (err == error.DrainPending) continue;
                return err;
            };
            try f.session.drainShutdown();
        }
        try f.pump();
        const report = try owner.destroyQuiescent();
        f.owner = null;
        try t.expectEqual(@as(u64, 0), report.sample_leases);
        try t.expectEqual(@as(u64, 0), report.live_instances);
    }
    try f.session.close();
    a.destroy(f.control);
    a.destroy(f);
}

test "lost bound Music route acknowledges actual epoch and generates accounted shutdown discard before true destruction" {
    const f = try Fixture.create();
    var live = true;
    defer if (live) finishLostMusicFixture(f) catch @panic("lost route retains cleanup custody");
    try f.attach(a);
    try f.load();
    try f.start();
    var first: [2]f32 = undefined;
    try f.session.renderInto(&first, 1);
    const pending = try f.session.accountingSnapshot();
    try t.expectEqual(@as(u64, 255), pending.pending_frames);
    try t.expect(f.session.signalLost());
    try f.session.serviceDeviceLoss(.restart_at_bar);
    const lost = try f.session.lossStatus();
    try t.expect(lost.lost and lost.pending);
    const flushed = try f.session.accountingSnapshot();
    try t.expectEqual(pending.device_epoch + 1, flushed.device_epoch);
    try t.expectEqual(pending.generated_frames, flushed.generated_frames);
    try t.expectEqual(pending.submitted_frames, flushed.submitted_frames);
    try t.expectEqual(pending.flushed_frames + pending.pending_frames, flushed.flushed_frames);
    try t.expectEqual(@as(u64, 0), flushed.pending_frames);
    try t.expect(!f.owner.?.deviceEpochAcceptedV1(lost.epoch));
    try t.expectError(error.DrainPending, f.session.reopen(lost.epoch));
    try f.pump();
    try t.expect(f.owner.?.deviceEpochAcceptedV1(lost.epoch));
    try t.expectEqual(lost.epoch, (try f.owner.?.deviceRecoveryStatusV1()).device_epoch);
    // Keep the genuine device unavailable. Never call renderInto as a shortcut
    // to cleanup, and do not clear lost/shutdown or manually release its token.
    try f.owner.?.shutdown();
    const call_before = f.session.renderer().callObservation();
    for (0..16) |_| {
        try f.pump();
        try f.session.drainShutdown();
        const actual = try f.session.accountingSnapshot();
        try t.expectEqual(lost.epoch, actual.device_epoch);
        try t.expectEqual(flushed.submitted_frames, actual.submitted_frames);
        try t.expectEqual(@as(u64, 0), actual.pending_frames);
        try t.expectEqual(actual.generated_frames, actual.submitted_frames + actual.flushed_frames);
        try t.expectEqual(actual.generated_frames - flushed.generated_frames, actual.flushed_frames - flushed.flushed_frames);
    }
    try f.pump();
    const drained = try f.session.accountingSnapshot();
    try t.expect(drained.generated_frames > flushed.generated_frames);
    try t.expect(f.session.renderer().callObservation().sequence > call_before.sequence);
    const report = try f.owner.?.destroyQuiescent();
    f.owner = null;
    try t.expectEqual(@as(u64, 0), report.sample_leases);
    try t.expectEqual(@as(u64, 0), report.live_instances);
    try t.expect((try f.session.lossStatus()).lost);
    try f.session.close();
    a.destroy(f.control);
    a.destroy(f);
    live = false;
}

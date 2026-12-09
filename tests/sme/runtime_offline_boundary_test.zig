//! Software-only tests: no hardware-tail, rebind or full stress claim.
const std = @import("std");
const audio = @import("bugu_audio");
const runtime = audio.runtime;
const device = audio.device;
const t = std.testing;
const a = t.allocator;
const source = [_]f32{0.125} ** 1024;
const Fixture = struct {
    control: *runtime.ControlRuntime,
    renderer: *runtime.RuntimeRenderer,
    backend: *device.RuntimeOfflineBackend,
    owner: runtime.SampleOwner,

    fn create() !*Fixture {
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
        self.backend = try a.create(device.RuntimeOfflineBackend);
        errdefer a.destroy(self.backend);
        try self.backend.initInPlace(self.renderer, 256, 2);
        return self;
    }

    fn destroy(self: *Fixture) void {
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

test "genuine pending tail is rejected unchanged then actually consumed before retry" {
    const f = try Fixture.create();
    defer f.destroy();
    const first = try f.backend.renderFrames(a, 1);
    defer a.free(first);
    const before = f.backend.adapter.accounting();
    try t.expectEqual(@as(u64, 255), before.pending_frames);
    const pending = try a.dupe(f32, f.backend.adapter.pending[f.backend.adapter.pending_start..][0..f.backend.adapter.pending_len]);
    defer a.free(pending);
    try t.expectError(error.PendingPcm, f.backend.acquireBoundaryV1());
    try t.expectEqualDeep(before, f.backend.adapter.accounting());
    try t.expectEqualSlices(f32, pending, f.backend.adapter.pending[f.backend.adapter.pending_start..][0..f.backend.adapter.pending_len]);
    const tail = try f.backend.renderFrames(a, 255);
    defer a.free(tail);
    try t.expectEqualSlices(f32, pending, tail);
    var nonzero = false;
    for (tail) |sample| {
        if (sample != 0) nonzero = true;
    }
    try t.expect(nonzero);
    const token = try f.backend.acquireBoundaryV1();
    defer f.backend.releaseBoundaryV1(token) catch unreachable;
    const result = try f.backend.validateBoundaryV1(token);
    try t.expectEqual(before.generated_frames, result.accounting.generated_frames);
    try t.expectEqual(before.device_epoch, result.accounting.device_epoch);
    try t.expectEqual(@as(u64, 0), result.accounting.pending_frames);
    try t.expectEqual(@as(u64, 0), result.accounting.flushed_frames);
    try t.expect(!result.hardware_tail_known);
}

test "boundary excludes every public adapter mutation and offline wrapper before effects" {
    const f = try Fixture.create();
    defer f.destroy();
    const token = try f.backend.acquireBoundaryV1();
    defer f.backend.releaseBoundaryV1(token) catch unreachable;
    const before = try f.backend.validateBoundaryV1(token);
    // These are current owner values under the actual held adapter/renderer
    // exclusion, not the cached observation returned by validateBoundaryV1.
    const actual_before = .{
        .accounting = f.backend.adapter.accounting(),
        .pending_start = f.backend.adapter.pending_start,
        .pending_len = f.backend.adapter.pending_len,
        .pending_first_frame = f.backend.adapter.pending_first_frame,
        .pending_epoch = f.backend.adapter.pending_epoch,
        .device_epoch = f.backend.adapter.device_epoch,
        .last_flush = f.backend.adapter.last_flush,
        .publication = f.backend.adapter.tryAccounting(),
        .witness_present = f.backend.adapter.witness != null,
        .semantic_present = f.backend.adapter.semantic_audio != null,
        .witness_callback_active = f.backend.adapter.witness_callback_active,
        .render_frame = f.renderer.renderFrame(),
        .render_call = f.renderer.callObservation(),
        .lost = f.backend.lost,
        .loss = f.backend.loss,
        .loss_queued = f.backend.loss_queued,
        .loss_pending = f.backend.loss_signal.pending.load(.acquire),
    };
    var pcm: [2]f32 = .{ 12, 34 };
    try t.expectError(error.InvalidState, f.backend.adapter.renderChecked(&pcm, 1));
    const negotiated = try device.NegotiatedOutput.prepare(.{}, &.{ .fl, .fr }, &.{ .fl, .fr });
    const scratch = try a.create([device.max_pending_samples]f32);
    defer a.destroy(scratch);
    try t.expectError(error.InvalidState, negotiated.render(&f.backend.adapter, scratch, &pcm, 1));
    try t.expectEqualSlices(f32, &.{ 12, 34 }, &pcm);
    try t.expectError(error.InvalidState, f.backend.adapter.changeEpoch(2));
    try t.expectError(error.InvalidState, f.backend.adapter.observeDelivery(1, .{ .exact = 0 }));
    // The boundary never exposes its renderer token. Deliberately invalid
    // caller token must not get past the adapter gate to touch witness state.
    const invalid: runtime.RuntimeRenderer.DeviceQuiescence = .{ .renderer = f.renderer, .context = f.control, .incarnation = 0 };
    const bridge = try a.create(device.render_witness.Bridge);
    defer a.destroy(bridge);
    try t.expectError(error.InvalidState, f.backend.adapter.attachWitnessQuiescent(bridge, invalid));
    try t.expectError(error.InvalidState, f.backend.adapter.closeWitnessQuiescent(invalid));
    try t.expectError(error.InvalidState, f.backend.adapter.detachWitnessQuiescent(invalid));
    try t.expectError(error.InvalidState, f.backend.adapter.drainShutdownQuiescent(invalid));
    try t.expectError(error.OfflineBackendBusy, f.backend.renderFrames(a, 1));
    try t.expectError(error.OfflineBackendBusy, f.backend.renderPcm(a, 1));
    var bytes: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try t.expectError(error.OfflineBackendBusy, f.backend.renderWav(&writer, 1));
    try t.expectEqual(@as(usize, 0), writer.buffered().len);
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(t.io, .{ .sub_path = "keep.wav", .data = "keep" });
    const path = try temp.dir.realPathFileAlloc(t.io, "keep.wav", a);
    defer a.free(path);
    try t.expectError(error.OfflineBackendBusy, f.backend.renderWavFile(t.io, path, 1));
    const contents = try temp.dir.readFileAlloc(t.io, "keep.wav", a, .limited(128));
    defer a.free(contents);
    try t.expectEqualStrings("keep", contents);
    try t.expectError(error.OfflineBackendBusy, f.backend.serviceDeviceLoss(.restart_at_bar));
    try t.expectError(error.OfflineBackendBusy, f.backend.reopen(1));
    try t.expectError(error.OfflineBackendBusy, f.backend.drainShutdown());
    try t.expectError(error.InvalidState, f.renderer.registerDeviceCallbacks());
    const actual_after: @TypeOf(actual_before) = .{
        .accounting = f.backend.adapter.accounting(),
        .pending_start = f.backend.adapter.pending_start,
        .pending_len = f.backend.adapter.pending_len,
        .pending_first_frame = f.backend.adapter.pending_first_frame,
        .pending_epoch = f.backend.adapter.pending_epoch,
        .device_epoch = f.backend.adapter.device_epoch,
        .last_flush = f.backend.adapter.last_flush,
        .publication = f.backend.adapter.tryAccounting(),
        .witness_present = f.backend.adapter.witness != null,
        .semantic_present = f.backend.adapter.semantic_audio != null,
        .witness_callback_active = f.backend.adapter.witness_callback_active,
        .render_frame = f.renderer.renderFrame(),
        .render_call = f.renderer.callObservation(),
        .lost = f.backend.lost,
        .loss = f.backend.loss,
        .loss_queued = f.backend.loss_queued,
        .loss_pending = f.backend.loss_signal.pending.load(.acquire),
    };
    try t.expectEqualDeep(actual_before, actual_after);
    const after = try f.backend.validateBoundaryV1(token);
    // Pointer identity is the contract; deep comparison would traverse the
    // entire live runtime graph (including nullable internal pointers).
    try t.expectEqual(before.renderer, after.renderer);
    try t.expectEqual(before.control, after.control);
    try t.expectEqual(before.serial, after.serial);
    try t.expectEqual(before.render_frame, after.render_frame);
    try t.expectEqual(before.render_call_sequence, after.render_call_sequence);
    try t.expectEqualDeep(before.accounting, after.accounting);
    try t.expectEqual(before.hardware_tail_known, after.hardware_tail_known);
}

test "wrong stale duplicate token and allocation failure do not release another claim" {
    const f = try Fixture.create();
    defer f.destroy();
    const other = try Fixture.create();
    defer other.destroy();
    const old = try f.backend.acquireBoundaryV1();
    try t.expectError(error.InvalidBoundary, other.backend.validateBoundaryV1(old));
    try f.backend.releaseBoundaryV1(old);
    try t.expectError(error.InvalidBoundary, f.backend.releaseBoundaryV1(old));
    const next = try f.backend.acquireBoundaryV1();
    try t.expect(next.serial > old.serial);
    try t.expectError(error.InvalidBoundary, f.backend.releaseBoundaryV1(old));
    _ = try f.backend.validateBoundaryV1(next);
    try f.backend.releaseBoundaryV1(next);
    var failing = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    try t.expectError(error.OutOfMemory, f.backend.renderFrames(failing.allocator(), 256));
    const after = try f.backend.acquireBoundaryV1();
    try f.backend.releaseBoundaryV1(after);
    try t.expect(f.backend.signalLost());
    try t.expectError(error.DeviceUnavailable, f.backend.acquireBoundaryV1());
}
const Probe = struct {
    backend: *device.RuntimeOfflineBackend,
    rejected: bool = false,
    fn run(self: *@This()) void {
        var output: [2]f32 = .{ 1, 2 };
        self.backend.adapter.renderChecked(&output, 1) catch |err| {
            self.rejected = err == error.InvalidState and output[0] == 1 and output[1] == 2;
            return;
        };
    }
};
test "real second thread direct adapter call cannot pass held boundary" {
    const f = try Fixture.create();
    defer f.destroy();
    const token = try f.backend.acquireBoundaryV1();
    defer f.backend.releaseBoundaryV1(token) catch unreachable;
    var probe: Probe = .{ .backend = f.backend };
    const thread = try std.Thread.spawn(.{}, Probe.run, .{&probe});
    thread.join();
    try t.expect(probe.rejected);
    _ = try f.backend.validateBoundaryV1(token);
}
const BlockingWriter = struct {
    writer: std.Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} },
    entered: std.atomic.Value(bool) = .init(false),
    released: std.atomic.Value(bool) = .init(false),
    backend: *device.RuntimeOfflineBackend,
    failed: bool = false,
    fn drain(w: *std.Io.Writer, _: []const []const u8, _: usize) std.Io.Writer.Error!usize {
        const self: *@This() = @fieldParentPtr("writer", w);
        self.entered.store(true, .release);
        while (!self.released.load(.acquire)) std.Thread.yield() catch {};
        return error.WriteFailed;
    }
    fn run(self: *@This()) void {
        self.backend.renderWav(&self.writer, 256) catch |err| {
            self.failed = err == error.WriteFailed;
            return;
        };
    }
};
test "actual in-flight WAV operation rejects boundary; writer error releases gate" {
    const f = try Fixture.create();
    defer f.destroy();
    var sink: BlockingWriter = .{ .backend = f.backend };
    const thread = try std.Thread.spawn(.{}, BlockingWriter.run, .{&sink});
    {
        defer {
            sink.released.store(true, .release);
            thread.join();
        }
        var attempts: usize = 0;
        while (!sink.entered.load(.acquire) and attempts < 1_000_000) : (attempts += 1) std.Thread.yield() catch {};
        try t.expect(sink.entered.load(.acquire));
        try t.expectError(error.OfflineBackendBusy, f.backend.acquireBoundaryV1());
    }
    try t.expect(sink.failed);
    const token = try f.backend.acquireBoundaryV1();
    try f.backend.releaseBoundaryV1(token);
}

test "ungated manual construction cannot acquire capability; real renderer registration rejects" {
    const f = try Fixture.create();
    defer f.destroy();
    const ungated = try a.create(device.RuntimeOfflineBackend);
    defer a.destroy(ungated);
    ungated.* = .{ .renderer = f.renderer, .adapter = try device.RuntimeFixedQuantumAdapter.init(f.renderer, 256, 2) };
    try t.expectError(error.UnsupportedBoundary, ungated.acquireBoundaryV1());
    try f.renderer.registerDeviceCallbacks();
    // Registration is real, but this test never starts any native callback.
    try t.expectError(error.DrainPending, f.backend.acquireBoundaryV1());
    f.renderer.unregisterDeviceCallbacksQuiescent();
    const token = try f.backend.acquireBoundaryV1();
    try f.backend.releaseBoundaryV1(token);
}

const LossProbe = struct {
    backend: *device.RuntimeOfflineBackend,
    direct_rejected: bool = false,
    first_accepted: bool = false,
    second_coalesced: bool = false,
    fn run(self: *@This()) void {
        var pcm: [2]f32 = .{ 17, 29 };
        self.backend.adapter.renderChecked(&pcm, 1) catch |err| {
            self.direct_rejected = err == error.InvalidState and pcm[0] == 17 and pcm[1] == 29;
        };
        self.first_accepted = self.backend.signalLost();
        self.second_coalesced = !self.backend.signalLost();
    }
};

test "loss notification coalesces while boundary held; invalidation preserves release and real recovery" {
    const f = try Fixture.create();
    defer f.destroy();
    const token = try f.backend.acquireBoundaryV1();
    const before = try f.backend.validateBoundaryV1(token);
    // Deterministic cross-thread ordering: token acquired before spawn; join
    // before reading worker results. Each worker call is bounded, no sleeps or
    // scheduling-dependent retry loop, and the first loss must not be dropped.
    var loss_probe: LossProbe = .{ .backend = f.backend };
    const loss_thread = try std.Thread.spawn(.{}, LossProbe.run, .{&loss_probe});
    loss_thread.join();
    try t.expect(loss_probe.direct_rejected);
    try t.expect(loss_probe.first_accepted);
    try t.expect(loss_probe.second_coalesced);
    try t.expect(f.backend.loss_signal.pending.load(.acquire));
    try t.expectError(error.DeviceUnavailable, f.backend.validateBoundaryV1(token));
    // New loss invalidates availability, not the ability to release custody.
    try f.backend.releaseBoundaryV1(token);
    try t.expect(f.backend.loss_signal.pending.load(.acquire));
    try t.expectError(error.DeviceUnavailable, f.backend.acquireBoundaryV1());
    try f.backend.serviceDeviceLoss(.restart_at_bar);
    const first_epoch = f.backend.adapter.accounting().device_epoch;
    try t.expectEqual(before.accounting.device_epoch + 1, first_epoch);
    try t.expect(f.backend.loss_queued);
    try f.backend.reopen(first_epoch);
    try t.expect(!f.backend.loss_signal.pending.load(.acquire));
    const pcm = try f.backend.renderFrames(a, 256);
    defer a.free(pcm);
    const next = try f.backend.acquireBoundaryV1();
    // notifyLost must enqueue before a busy service error, never discard loss.
    try t.expectError(error.OfflineBackendBusy, f.backend.notifyLost());
    try t.expect(f.backend.loss_signal.pending.load(.acquire));
    try t.expect(!f.backend.signalLost());
    try t.expectError(error.DeviceUnavailable, f.backend.validateBoundaryV1(next));
    try f.backend.releaseBoundaryV1(next);
    try f.backend.serviceDeviceLoss(.restart_at_bar);
    const second_epoch = f.backend.adapter.accounting().device_epoch;
    try t.expectEqual(first_epoch + 1, second_epoch);
    try f.backend.reopen(second_epoch);
    const final = try f.backend.acquireBoundaryV1();
    try f.backend.releaseBoundaryV1(final);
    // This public Runtime fixture has no MusicRuntime owner: production owner
    // ack/reopen cases remain covered by existing device recovery regressions.
}

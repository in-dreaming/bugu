//! Actual software backend boundary reads, not physical-output/stress evidence.
const std = @import("std");
const audio = @import("bugu_audio");
const c = @import("sme-stress-coverage");
const f = @import("sme-runtime-v1-fixture");
const a = std.testing.allocator;
const t = std.testing;

fn expectExecuted(run: *f.Run, ticket: audio.music.MusicRequestTicketV1) !void {
    var accepted: usize = 0;
    var executed: usize = 0;
    while (try run.owner.pollReceiptV1()) |receipt| {
        try t.expectEqual(ticket, receipt.ticket);
        switch (receipt.event) {
            .accepted => accepted += 1,
            .terminal => |terminal| {
                try t.expect(terminal == .executed);
                try t.expectEqual(.executed, terminal.executed.outcome);
                executed += 1;
            },
        }
    }
    try t.expectEqual(@as(usize, 1), accepted);
    try t.expectEqual(@as(usize, 1), executed);
}

test "actual public music run accounting snapshot preserves acquisition facts" {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch unreachable;
    try run.load();
    // Do not use fixture.start(): it consumes the first 256-frame buffer.
    // Authored pulses at source 0/24 precede a legitimate silent 128..384 span.
    const ticket = try run.owner.start(run.bank.?, f.source.state_calm);
    try run.pump();
    const pcm = try run.render(256);
    defer a.free(pcm);
    try t.expect(f.peak(pcm) > 0);
    try run.pump();
    try expectExecuted(run, ticket);
    const token = try run.backend.acquireBoundaryV1();
    defer run.backend.releaseBoundaryV1(token) catch unreachable;
    const original = try run.backend.validateBoundaryV1(token);
    const snapshot = try c.takeAccountingBoundary(100, &run.backend, token);
    try t.expectEqualDeep(original.accounting, snapshot.accounting);
    try t.expectEqual(original.render_frame, snapshot.render_frame);
    try t.expectEqual(original.render_call_sequence, snapshot.render_call_sequence);
    try t.expectEqual(token.serial, snapshot.backend_local_serial);
    try t.expectEqual(.adapter_lifetime_cumulative, snapshot.range);
    try t.expectEqual(.acquisition_cached, snapshot.time_semantics);
    try t.expectEqual(.frames, snapshot.frame_unit);
    try t.expect(!snapshot.hardware_tail_known);
    try t.expectEqual(@as(u64, 0), snapshot.accounting.pending_frames);
    try t.expectEqual(snapshot.accounting.generated_frames, snapshot.accounting.submitted_frames + snapshot.accounting.flushed_frames);
    // This proves wrapper effects are rejected by the actual held boundary,
    // not by comparing two copies of the same cached observation.
    try t.expectError(error.OfflineBackendBusy, run.backend.renderFrames(a, 1));
    // Labels do not authenticate a host-run start: a second label intentionally
    // returns the SAME adapter-lifetime facts, not new per-run frame totals.
    const relabelled = try c.takeAccountingBoundary(101, &run.backend, token);
    try t.expectEqualDeep(snapshot.accounting, relabelled.accounting);
    try t.expectEqual(@as(u64, 101), relabelled.host_run_id);
}

test "actual pending PCM must be consumed rather than flushed to obtain snapshot" {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch unreachable;
    try run.load();
    // Do not use fixture.start(): it consumes the first 256-frame buffer.
    // Authored pulses at source 0/24 precede a legitimate silent 128..384 span.
    const ticket = try run.owner.start(run.bank.?, f.source.state_calm);
    try run.pump();
    const first = try run.render(1);
    defer a.free(first);
    const before = run.backend.adapter.accounting();
    try t.expectEqual(@as(u64, 255), before.pending_frames);
    try t.expectError(error.PendingPcm, run.backend.acquireBoundaryV1());
    try t.expectEqualDeep(before, run.backend.adapter.accounting());
    const tail = try run.render(255);
    defer a.free(tail);
    try t.expect(f.peak(tail) > 0);
    // Execution happened in generated PCM; now the actual pending tail is submitted.
    try run.pump();
    try expectExecuted(run, ticket);
    const token = try run.backend.acquireBoundaryV1();
    defer run.backend.releaseBoundaryV1(token) catch unreachable;
    const snapshot = try c.takeAccountingBoundary(102, &run.backend, token);
    try t.expectEqual(before.generated_frames, snapshot.accounting.generated_frames);
    try t.expectEqual(before.submitted_frames + 255, snapshot.accounting.submitted_frames);
    try t.expectEqual(before.flushed_frames, snapshot.accounting.flushed_frames);
    try t.expectEqual(@as(u64, 0), snapshot.accounting.pending_frames);
}

test "zero acquisition is valid accounting not evidence of performed work" {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch unreachable;
    const token = try run.backend.acquireBoundaryV1();
    defer run.backend.releaseBoundaryV1(token) catch unreachable;
    try t.expectError(error.InvalidRun, c.takeAccountingBoundary(0, &run.backend, token));
    const snapshot = try c.takeAccountingBoundary(103, &run.backend, token);
    try t.expectEqual(@as(u64, 0), snapshot.accounting.generated_frames);
    try t.expectEqual(@as(u64, 0), snapshot.accounting.submitted_frames);
    try t.expectEqual(@as(u64, 0), snapshot.accounting.flushed_frames);
}

test "wrong backend released token and old serial cannot authenticate a new boundary" {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    defer run.finish() catch unreachable;
    const other = try f.Run.create(.{ .control_driver = .integrated });
    defer other.finish() catch unreachable;
    const old = try run.backend.acquireBoundaryV1();
    var old_held = true;
    defer if (old_held) run.backend.releaseBoundaryV1(old) catch unreachable;
    try t.expectError(error.InvalidBoundary, c.takeAccountingBoundary(104, &other.backend, old));
    const owned_copy = try c.takeAccountingBoundary(104, &run.backend, old);
    try run.backend.releaseBoundaryV1(old);
    old_held = false;
    try t.expectError(error.InvalidBoundary, c.takeAccountingBoundary(104, &run.backend, old));
    const next = try run.backend.acquireBoundaryV1();
    defer run.backend.releaseBoundaryV1(next) catch unreachable;
    try t.expect(next.serial > old.serial);
    try t.expectError(error.InvalidBoundary, c.takeAccountingBoundary(104, &run.backend, old));
    _ = try c.takeAccountingBoundary(104, &run.backend, next);
    // Historical plain value survives release, but conveys no current authority.
    try t.expectEqual(old.serial, owned_copy.backend_local_serial);
}

test "actual loss invalidates bridge without swallowing release custody" {
    // Bare public Runtime owners avoid claiming MusicRuntime recovery coverage.
    const control = try audio.ControlRuntime.create(a);
    defer a.destroy(control);
    const renderer = try a.create(audio.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.initInPlace(control, 48000);
    const backend = try a.create(audio.RuntimeOfflineBackend);
    defer a.destroy(backend);
    try backend.initInPlace(renderer, 256, 2);
    defer {
        control.submitShutdown() catch unreachable;
        _ = control.controlTick(audio.runtime.max_control_drain) catch unreachable;
        var tail: [512]f32 = undefined;
        renderer.render(&tail, 256, 2);
        _ = control.controlTick(audio.runtime.max_control_drain) catch unreachable;
        control.destroy() catch unreachable;
    }
    const token = try backend.acquireBoundaryV1();
    var token_held = true;
    defer if (token_held) backend.releaseBoundaryV1(token) catch unreachable;
    _ = try c.takeAccountingBoundary(105, backend, token);
    try t.expect(backend.signalLost());
    try t.expectError(error.DeviceUnavailable, c.takeAccountingBoundary(105, backend, token));
    try backend.releaseBoundaryV1(token);
    token_held = false;
    try t.expectError(error.InvalidBoundary, c.takeAccountingBoundary(105, backend, token));
    try t.expectError(error.DeviceUnavailable, backend.acquireBoundaryV1());
    // No reset of internal fields: drive the actual public recovery lifecycle.
    try backend.serviceDeviceLoss(.restart_at_bar);
    try backend.reopen(backend.adapter.accounting().device_epoch);
    const recovered = try backend.acquireBoundaryV1();
    defer backend.releaseBoundaryV1(recovered) catch unreachable;
    _ = try c.takeAccountingBoundary(105, backend, recovered);
}

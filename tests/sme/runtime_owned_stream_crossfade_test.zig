//! Fresh bounded opaque profile root. Source only; no prior provider root run.
const host_module = @import("sme-owned-stream-crossfade-connected");
const f = host_module.f;
const t = f.t;
const std = @import("std");
const Host = host_module.Host;
fn finish(host: *Host, finished: *bool) !void { try host.finish(); finished.* = true; }

test "explicit opaque linear profile rejects zero selection and nonempty generic config" {
    try f.beginBudget(); defer f.endBudget();
    const bytes = try f.build(); defer f.a.free(bytes);
    const admission = try f.base.admissionFromBank(f.a, bytes);
    const zero = [_]f32{0};
    const sfx: f.Session.SfxInput = .{ .event_id = f.h.event_id, .mono_48k_samples = &zero };
    try t.expectError(error.UnsupportedCapability, f.Session.createDirectStreamCrossfadeV1(f.a, f.config, admission, sfx, 0));
    const Binding = std.meta.Child(@FieldType(@FieldType(f.music.MusicRuntimeConfigV1, "crossfade"), "bindings"));
    const bindings = [_]Binding{.{ .transition_id = f.transition_id, .curve = .linear }};
    var wrong = f.config; wrong.crossfade = .{ .bindings = &bindings };
    try t.expectError(error.UnsupportedCapability, f.Session.createDirectStreamCrossfadeV1(f.a, wrong, admission, sfx, f.transition_id));
    wrong = f.config; wrong.quantum_frames = 512;
    try t.expectError(error.UnsupportedCapability, f.Session.createDirectStreamCrossfadeV1(f.a, wrong, admission, sfx, f.transition_id));
}
fn failedLoad(host: *Host, ticket: f.music.MusicLoadTicketV1, expected: f.music.MusicRuntimeFailureV1) !void {
    for (0..64) |_| {
        _ = try host.worker.one();
        const result = try host.session.pollLoad(ticket);
        if (result == .pending) continue;
        try t.expect(result == .failed);
        try t.expectEqual(expected, result.failed);
        try host.session.acknowledgeLoad(ticket);
        host.load_ticket = null;
        try t.expectError(error.InvalidHandle, host.session.pollLoad(ticket));
        return;
    }
    return error.FixedFailedLoadBudgetExceeded;
}
test "default and direct initial loads enforce profile and real failed cancelled source custody" {
    try f.beginBudget(); defer f.endBudget();
    {
        const host = try Host.create(false); var finished = false; defer if (!finished) host.cleanup();
        try t.expectError(error.UnsupportedCapability, host.session.loadDirectStreamCrossfade(host.bytes, host.provider.api()));
        try t.expectEqual(@as(usize, 0), host.actual.counts.binds);
        try t.expectEqual(@as(usize, 0), host.actual.counts.opened);
        try finish(host, &finished);
    }
    {
        const host = try Host.create(true); var finished = false; defer if (!finished) host.cleanup();
        try t.expectError(error.UnsupportedCapability, host.session.loadPlain(host.bytes));
        try t.expectEqual(@as(usize, 0), host.actual.counts.binds);
        try finish(host, &finished);
    }
    // Three explicitly additional initial-load subscenarios; each owns a
    // separate sequential Host/Worker/provider and stays inside this120s case.
    {
        const host = try Host.createVariant(true, .sequence_selector); var finished = false; defer if (!finished) host.cleanup();
        const ticket = try host.session.loadDirectStreamCrossfade(host.bytes, host.provider.api()); host.load_ticket = ticket;
        try failedLoad(host, ticket, .unsupported_capability);
        try t.expectEqual(@as(usize, 0), host.actual.counts.binds);
        try t.expectEqual(@as(usize, 0), host.actual.counts.opened);
        try t.expectEqual(@as(usize, 0), host.provider.inner.count);
        try finish(host, &finished);
    }
    {
        const host = try Host.create(true); var finished = false; defer if (!finished) host.cleanup();
        host.provider.inner.fault = .{ .operation = .open, .attempt = 4 };
        const ticket = try host.session.loadDirectStreamCrossfade(host.bytes, host.provider.api()); host.load_ticket = ticket;
        try failedLoad(host, ticket, .source_unavailable);
        try t.expectEqual(@as(usize, 4), host.provider.inner.attempts[@intFromEnum(f.h.Operation.open)]);
        try t.expectEqual(@as(usize, 1), host.actual.counts.binds);
        try t.expectEqual(@as(usize, 3), host.actual.counts.opened);
        try t.expectEqual(@as(usize, 3), host.actual.counts.closed);
        try t.expectEqual(@as(usize, 1), host.actual.counts.unbound);
        try host.provider.inner.expectReturned();
        try finish(host, &finished);
    }
    {
        const host = try Host.create(true); var finished = false; defer if (!finished) host.cleanup();
        const ticket = try host.session.loadDirectStreamCrossfade(host.bytes, host.provider.api()); host.load_ticket = ticket;
        // Real compiled-content preparation completed, but V2 source work is
        // still queued. No render or fake cancellation API is involved.
        try t.expect(try host.worker.one());
        try t.expect((try host.session.pollLoad(ticket)) == .pending);
        try t.expectEqual(@as(usize, 0), host.actual.counts.binds);
        try host.session.beginShutdown();
        try failedLoad(host, ticket, .cancelled);
        try t.expectEqual(@as(usize, 0), host.actual.counts.binds);
        try t.expectEqual(@as(usize, 0), host.actual.counts.opened);
        try t.expectEqual(@as(usize, 0), host.provider.inner.count);
        try t.expectEqual(@as(u64, 0), (try host.session.status()).frame);
        try finish(host, &finished);
    }
}
test "opaque same bank 8 real streams executes one linear DIRECT with all 6000 overlap frames checked" {
    try f.beginBudget(); defer f.endBudget();
    const host = try Host.create(true); var finished = false; defer if (!finished) host.cleanup();
    var oracle = try f.Oracle.init(host.bytes); defer oracle.deinit();
    try host.load();
    const bank = host.bank.?;
    try t.expectEqual(@as(usize, 8), host.actual.counts.opened);
    const initial = try host.start();
    const ticket = try host.session.requestStreamCrossfadeState(bank, f.state_target);
    const target = try host.wait(ticket);
    try t.expect(target == .executed);
    std.debug.print("crossfade target executed: source_ids={any} reads_by_source={any} worker_calls={d}\n", .{ host.provider.source_ids, host.provider.reads_by_source, host.worker.calls });
    const onset = target.executed.effective_frame;
    try t.expectEqual(initial.effective_frame + f.exit_frame, onset);
    try host.renderTo(onset + f.fade_frames + 1024);
    // No overlap exclusion or fitted alignment; every stereo sample in the
    // fade including its first/last frames uses actual receipt anchors.
    try oracle.expectRange(host.pcm[0..host.frames * 2], initial.effective_frame, onset, initial.effective_frame + 1024, onset + f.fade_frames + 512);
    try t.expectEqual(f.segment_target, (try host.session.snapshot()).committed_segment);
    try t.expectEqualDeep(bank, (try host.session.bindingIdentity()).bank);
    try t.expectEqual(@as(usize, 8), host.actual.counts.live);
    try t.expectEqual(@as(usize, 0), host.actual.counts.closed);
    // Both sources share this generation: outgoing group retirement is not
    // falsely reported as provider close/unbind; those happen at shutdown.
    const d = try host.session.shutdownStatus();
    try t.expectEqual(@as(u32, 8), host.peak_instances);
    try t.expectEqual(@as(u32, 8), host.peak_windows);
    try t.expectEqual(@as(u32, 0), d.retired_music_groups);
    try t.expectEqual(@as(u32, 4), d.prepared_stream_windows);
    const before = host.receipt_count;
    try t.expectError(error.InvalidState, host.session.requestStreamCrossfadeState(bank, f.state_target));
    try host.collect(); try t.expectEqual(before, host.receipt_count);
    // The oracle is intentionally freed before the host only by its defer;
    // it owns independent decoded arrays, never borrowed bank/provider memory.
    try finish(host, &finished);
}
const WrongThread = struct {
    host: *Host, observed: ?anyerror = null,
    fn call(self: *WrongThread) void { _ = self.host.session.requestStreamCrossfadeState(self.host.bank.?, f.state_target) catch |err| blk: { self.observed = err; break :blk undefined; }; }
};
test "opaque direct Ready identity thread and Busy preserve precise ticket ownership" {
    try f.beginBudget(); defer f.endBudget();
    const host = try Host.create(true); var finished = false; defer if (!finished) host.cleanup();
    try host.load();
    try t.expectError(error.InvalidState, host.session.requestStreamCrossfadeState(host.bank.?, f.state_target));
    var wrong = host.bank.?; wrong.context += 1;
    try t.expectError(error.WrongContext, host.session.requestStreamCrossfadeState(wrong, f.state_target));
    wrong = host.bank.?; wrong.asset_generation += 1;
    try t.expectError(error.StaleAssetGeneration, host.session.requestStreamCrossfadeState(wrong, f.state_target));
    var other: WrongThread = .{ .host = host }; const thread = try std.Thread.spawn(.{}, WrongThread.call, .{&other}); thread.join();
    try t.expectEqual(error.WrongThread, other.observed.?);
    try host.collect(); try t.expectEqual(@as(usize, 0), host.receipt_count);
    _ = try host.start();
    try t.expectEqual(@as(u64, 1), host.receipts[0].ticket.request_id);
    const before_invalid = host.receipt_count;
    try t.expectError(error.InvalidState, host.session.requestStreamCrossfadeState(host.bank.?, @enumFromInt(0)));
    try t.expectError(error.InvalidState, host.session.requestStreamCrossfadeState(host.bank.?, f.state_source));
    try t.expectError(error.UnsupportedCapability, host.session.setResidentContextBool(host.bank.?, f.music.MusicContextId.fromName("no-context") catch unreachable, true));
    try host.collect(); try t.expectEqual(before_invalid, host.receipt_count);
    const original = try host.session.requestStreamCrossfadeState(host.bank.?, f.state_target);
    try host.pending();
    const busy = try host.session.requestStreamCrossfadeState(host.bank.?, f.state_target);
    const rejected = try host.wait(busy);
    try t.expect(rejected == .rejected); try t.expectEqual(.request_in_progress, rejected.rejected);
    try t.expect((try host.pair(original)) == null);
    const result = try host.wait(original); try t.expect(result == .executed);
    try finish(host, &finished);
}
test "opaque direct target last-source read failure rejects once and preserves source PCM and custody" {
    try f.beginBudget(); defer f.endBudget();
    const host = try Host.create(true); var finished = false; defer if (!finished) host.cleanup();
    var oracle = try f.Oracle.init(host.bytes); defer oracle.deinit();
    try host.load(); const initial = try host.start();
    // Worker is handshake-idle; this is a real callback fault before the
    // delegate's read, not forged readiness or a rewritten ring cursor.
    try t.expect(host.provider.target_last != null);
    host.provider.fail_target_once = true;
    const ticket = try host.session.requestStreamCrossfadeState(host.bank.?, f.state_target);
    var observed = false;
    for (0..32) |_| {
        host.step() catch |err| { try t.expectEqual(error.SourceReadFailed, err); observed = true; break; };
    }
    if (!observed) try host.diagnose();
    try t.expect(observed);
    try host.collect();
    const terminal = try host.wait(ticket);
    try t.expect(terminal == .rejected); try t.expectEqual(.source_io, terminal.rejected);
    try t.expectEqual(@as(usize, 1), host.provider.failures);
    try host.renderTo(host.frames + 2048);
    try t.expectEqual(f.segment_source, (try host.session.snapshot()).committed_segment);
    try oracle.expectRange(host.pcm[0..host.frames * 2], initial.effective_frame, null, initial.effective_frame + 1024, host.frames);
    try t.expectEqual(@as(u32, 4), (try host.session.shutdownStatus()).prepared_stream_windows);
    try finish(host, &finished);
}
test "opaque direct pre-onset stop cancels target exactly once before its first sample" {
    try f.beginBudget(); defer f.endBudget();
    const host = try Host.create(true); var finished = false; defer if (!finished) host.cleanup();
    var oracle = try f.Oracle.init(host.bytes); defer oracle.deinit();
    try host.load(); const initial = try host.start();
    const target = try host.session.requestStreamCrossfadeState(host.bank.?, f.state_target); try host.pending();
    try t.expect(host.frames < initial.effective_frame + f.exit_frame);
    const stop = try host.session.stop(host.bank.?);
    const stopped = try host.wait(stop); try t.expect(stopped == .executed);
    const cancelled = (try host.pair(target)) orelse return error.MissingCancelledTerminal;
    try t.expect(cancelled == .rejected); try t.expectEqual(.cancelled, cancelled.rejected);
    try t.expect(stopped.executed.effective_frame < initial.effective_frame + f.exit_frame);
    try host.stopped();
    if (stopped.executed.effective_frame > initial.effective_frame + 1024)
        try oracle.expectRange(host.pcm[0..host.frames * 2], initial.effective_frame, null, initial.effective_frame + 1024, stopped.executed.effective_frame);
    for (host.pcm[@intCast((stopped.executed.effective_frame + 32) * 2)..host.frames * 2]) |sample| try t.expectApproxEqAbs(@as(f32, 0), sample, 0.000001);
    try finish(host, &finished);
}
test "opaque direct emergency stop during overlap drains both groups with independent release PCM" {
    try f.beginBudget(); defer f.endBudget();
    const host = try Host.create(true); var finished = false; defer if (!finished) host.cleanup();
    var oracle = try f.Oracle.init(host.bytes); defer oracle.deinit();
    try host.load(); const initial = try host.start();
    const target = try host.wait(try host.session.requestStreamCrossfadeState(host.bank.?, f.state_target)); try t.expect(target == .executed);
    const onset = target.executed.effective_frame;
    try host.renderTo(onset + 1024);
    const stopped = try host.wait(try host.session.stop(host.bank.?)); try t.expect(stopped == .executed);
    const at = stopped.executed.effective_frame;
    try t.expect(at > onset and at + 32 < onset + f.fade_frames);
    try host.renderTo(at + 256); try host.stopped();
    try oracle.expectRange(host.pcm[0..host.frames * 2], initial.effective_frame, onset, onset, at);
    try f.expectStopped(&oracle, host.pcm[0..host.frames * 2], initial.effective_frame, onset, at, host.frames);
    try t.expectEqual(@as(u32, 0), (try host.session.shutdownStatus()).prepared_stream_windows);
    try finish(host, &finished);
}
test "opaque direct queued shutdown retains stopped terminal and rejects subsequent entry" {
    try f.beginBudget(); defer f.endBudget();
    const host = try Host.create(true); var finished = false; defer if (!finished) host.cleanup();
    try host.load(); _ = try host.start();
    const ticket = try host.session.requestStreamCrossfadeState(host.bank.?, f.state_target);
    try host.session.beginShutdown(); try host.collect();
    const rejected = (try host.pair(ticket)) orelse return error.MissingShutdownTerminal;
    try t.expect(rejected == .rejected); try t.expectEqual(.runtime_stopped, rejected.rejected);
    try t.expectError(error.RuntimeStopped, host.session.requestStreamCrossfadeState(host.bank.?, f.state_target));
    try finish(host, &finished);
}

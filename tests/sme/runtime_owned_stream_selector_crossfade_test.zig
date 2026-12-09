//! Source-only proposal: nine bounded cases, eight sequential normal Workers.
const host_module = @import("sme-owned-stream-selector-crossfade-connected");
const f = host_module.f;
const t = f.t;
const Host = host_module.Host;
fn finish(host: *Host, finished: *bool) !void {
    try host.finish();
    finished.* = true;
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
        return;
    }
    return error.FixedFailedLoadBudgetExceeded;
}
test "selector fade constructor is explicit and rejects zero transition and oversized quantum" {
    try f.beginBudget();
    defer f.endBudget();
    const bytes = try f.build();
    defer f.a.free(bytes);
    const admission = try f.base.admissionFromBank(f.a, bytes);
    const zero = [_]f32{0};
    const sfx: f.Session.SfxInput = .{ .event_id = f.h.event_id, .mono_48k_samples = &zero };
    try t.expectError(error.UnsupportedCapability, f.Session.createSelectorStreamCrossfadeV1(f.a, f.config, admission, sfx, .{ 0, f.transition_ids[1] }));
    try t.expectError(error.UnsupportedCapability, f.Session.createSelectorStreamCrossfadeV1(f.a, f.config, admission, sfx, .{ f.transition_ids[0], f.transition_ids[0] }));
    var wrong = f.config;
    wrong.quantum_frames = 512;
    try t.expectError(error.UnsupportedCapability, f.Session.createSelectorStreamCrossfadeV1(f.a, wrong, admission, sfx, f.transition_ids));
}
test "selector fade noncanonical authored selector rejects before any provider open" {
    try f.beginBudget();
    defer f.endBudget();
    const host = try Host.createVariant(true, .sequence_selector);
    var finished = false;
    defer if (!finished) host.cleanup();
    const ticket = try host.session.loadDirectStreamCrossfade(host.bytes, host.provider.api());
    host.load_ticket = ticket;
    try failedLoad(host, ticket, .unsupported_capability);
    const noncomplementary = try f.buildVariant(.noncomplementary);
    defer f.a.free(noncomplementary);
    // Same Worker, no provider bind ever occurs for either rejected candidate.
    const second = try host.session.loadDirectStreamCrossfade(noncomplementary, host.provider.api());
    host.load_ticket = second;
    try failedLoad(host, second, .unsupported_capability);
    try t.expectEqual(@as(usize, 0), host.actual.counts.binds);
    try t.expectEqual(@as(usize, 0), host.actual.counts.opened);
    try finish(host, &finished);
}
fn branch(enabled: bool) !void {
    try f.beginBudget();
    defer f.endBudget();
    const host = try Host.create(true);
    var finished = false;
    defer if (!finished) host.cleanup();
    var oracle = try f.Oracle.init(host.bytes);
    defer oracle.deinit();
    oracle.selected = enabled;
    try host.load();
    const bank = host.bank.?;
    try t.expectEqual(@as(usize, 12), host.actual.counts.opened);
    const initial = try host.start();
    const before_reads = host.provider.reads_by_source;
    try host.boolean(enabled);
    try t.expectEqual(f.segment_source, (try host.session.snapshot()).committed_segment);
    const ticket = try host.session.requestStreamCrossfadeState(bank, f.state_target);
    const target = try host.wait(ticket);
    try t.expect(target == .executed);
    const onset = target.executed.effective_frame;
    try t.expectEqual(initial.effective_frame + f.exit_frame, onset);
    try host.renderTo(onset + f.fade_frames + 1024);
    try oracle.expectRange(host.pcm[0 .. host.frames * 2], initial.effective_frame, onset, initial.effective_frame + 1024, onset + f.fade_frames + 512);
    try t.expectEqual(if (enabled) f.segment_alternate else f.segment_target, (try host.session.snapshot()).committed_segment);
    try t.expectEqualDeep(bank, (try host.session.bindingIdentity()).bank);
    try t.expectEqual(@as(u32, 8), host.peak_instances);
    try t.expectEqual(@as(u32, 8), host.peak_windows);
    try t.expectEqual(@as(u32, 4), (try host.session.shutdownStatus()).prepared_stream_windows);
    // Unselected handles may have initial metadata reads; no additional reads
    // are allowed during this transition, and peak windows remains eight.
    const unused: usize = if (enabled) 4 else 8;
    for (unused..unused + 4) |i| try t.expectEqual(before_reads[i], host.provider.reads_by_source[i]);
    try t.expectError(error.InvalidState, host.session.setStreamCrossfadeContextBool(bank, f.context_key, !enabled));
    try finish(host, &finished);
}
test "false context selects first real four-stream target and entire125ms PCM" {
    try branch(false);
}
test "true context selects distinct real four-stream target and entire125ms PCM" {
    try branch(true);
}
test "selector context identity Ready unknown-key and shutdown preserve receipts and source" {
    try f.beginBudget();
    defer f.endBudget();
    const host = try Host.create(true);
    var finished = false;
    defer if (!finished) host.cleanup();
    try host.load();
    try t.expectError(error.InvalidState, host.session.setStreamCrossfadeContextBool(host.bank.?, f.context_key, true));
    _ = try host.start();
    var wrong = host.bank.?;
    wrong.context += 1;
    try t.expectError(error.WrongContext, host.session.setStreamCrossfadeContextBool(wrong, f.context_key, true));
    wrong = host.bank.?;
    wrong.asset_generation += 1;
    try t.expectError(error.StaleAssetGeneration, host.session.setStreamCrossfadeContextBool(wrong, f.context_key, true));
    try t.expectError(error.InvalidState, host.session.setStreamCrossfadeContextBool(host.bank.?, @enumFromInt(0), true));
    const unknown = try host.session.setStreamCrossfadeContextBool(host.bank.?, f.music.MusicContextId.fromName("unknown-selector-key") catch unreachable, true);
    try t.expectError(error.InvalidMusicGraph, host.tick());
    try host.collect();
    const rejected = (try host.pair(unknown)) orelse return error.MissingRejectedTerminal;
    try t.expect(rejected == .rejected);
    try t.expectEqual(.invalid_bank, rejected.rejected);
    try host.boolean(false);
    try t.expectEqual(f.segment_source, (try host.session.snapshot()).committed_segment);
    try host.session.beginShutdown();
    try t.expectError(error.RuntimeStopped, host.session.setStreamCrossfadeContextBool(host.bank.?, f.context_key, true));
    try finish(host, &finished);
}
test "queued and preparing context Busy does not overwrite frozen selector choice" {
    try f.beginBudget();
    defer f.endBudget();
    const host = try Host.create(true);
    var finished = false;
    defer if (!finished) host.cleanup();
    try host.load();
    _ = try host.start();
    try host.boolean(false);
    const transition = try host.session.requestStreamCrossfadeState(host.bank.?, f.state_target);
    const queued = try host.session.setStreamCrossfadeContextBool(host.bank.?, f.context_key, true);
    const busy = try host.wait(queued);
    try t.expect(busy == .rejected);
    try t.expectEqual(.request_in_progress, busy.rejected);
    const pending = try host.session.setStreamCrossfadeContextBool(host.bank.?, f.context_key, true);
    const busy2 = try host.wait(pending);
    try t.expect(busy2 == .rejected);
    try t.expectEqual(.request_in_progress, busy2.rejected);
    const executed = try host.wait(transition);
    try t.expect(executed == .executed);
    try t.expectError(error.RequestInProgress, host.session.setStreamCrossfadeContextBool(host.bank.?, f.context_key, true));
    try host.renderTo(executed.executed.effective_frame + f.fade_frames + 512);
    try t.expectEqual(f.segment_target, (try host.session.snapshot()).committed_segment);
    try finish(host, &finished);
}
test "selector twelve-source partial open failure returns all eleven real handles" {
    try f.beginBudget();
    defer f.endBudget();
    const host = try Host.create(true);
    var finished = false;
    defer if (!finished) host.cleanup();
    host.provider.inner.fault = .{ .operation = .open, .attempt = 12 };
    const ticket = try host.session.loadDirectStreamCrossfade(host.bytes, host.provider.api());
    host.load_ticket = ticket;
    try failedLoad(host, ticket, .source_unavailable);
    try t.expectEqual(@as(usize, 11), host.actual.counts.opened);
    try t.expectEqual(@as(usize, 11), host.actual.counts.closed);
    try t.expectEqual(@as(usize, 0), host.actual.counts.live);
    try host.provider.inner.expectReturned();
    try finish(host, &finished);
}
test "selector pre-onset stop cancels frozen branch and a fresh start can choose again" {
    try f.beginBudget();
    defer f.endBudget();
    const host = try Host.create(true);
    var finished = false;
    defer if (!finished) host.cleanup();
    try host.load();
    _ = try host.start();
    try host.boolean(true);
    const target = try host.session.requestStreamCrossfadeState(host.bank.?, f.state_target);
    try host.pending();
    const stop = try host.session.stop(host.bank.?);
    try t.expect((try host.wait(stop)) == .executed);
    const cancelled = (try host.pair(target)) orelse return error.MissingCancelledTerminal;
    try t.expect(cancelled == .rejected);
    try t.expectEqual(.cancelled, cancelled.rejected);
    try host.stopped();
    _ = try host.start();
    try host.boolean(false);
    const retry = try host.session.requestStreamCrossfadeState(host.bank.?, f.state_target);
    try t.expect((try host.wait(retry)) == .executed);
    try t.expectEqual(f.segment_target, (try host.session.snapshot()).committed_segment);
    try finish(host, &finished);
}
test "selected alternate last-source read fault rejects once and preserves original source PCM" {
    try f.beginBudget();
    defer f.endBudget();
    const host = try Host.create(true);
    var finished = false;
    defer if (!finished) host.cleanup();
    var oracle = try f.Oracle.init(host.bytes);
    defer oracle.deinit();
    try host.load();
    const initial = try host.start();
    try host.boolean(true);
    try t.expect(host.provider.target_last != null);
    host.provider.fail_target_once = true;
    const ticket = try host.session.requestStreamCrossfadeState(host.bank.?, f.state_target);
    var observed = false;
    for (0..32) |_| {
        host.step() catch |err| {
            try t.expectEqual(error.SourceReadFailed, err);
            observed = true;
            break;
        };
    }
    try t.expect(observed);
    try host.collect();
    const terminal = try host.wait(ticket);
    try t.expect(terminal == .rejected);
    try t.expectEqual(.source_io, terminal.rejected);
    try t.expectEqual(@as(usize, 1), host.provider.failures);
    try host.renderTo(host.frames + 2048);
    try t.expectEqual(f.segment_source, (try host.session.snapshot()).committed_segment);
    try oracle.expectRange(host.pcm[0 .. host.frames * 2], initial.effective_frame, null, initial.effective_frame + 1024, host.frames);
    try t.expectEqual(@as(u32, 4), (try host.session.shutdownStatus()).prepared_stream_windows);
    try finish(host, &finished);
}

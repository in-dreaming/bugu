//! New narrow synthetic-memory root; exactly ten cases. No test has been run.
const connected = @import("sme-owned-stream-stage-connected");
const h = connected.support;
const Host = connected.Host;
const std = h.std;
const t = h.t;
const a = h.a;
const f = h.f;

fn end(host: *Host, finished: *bool) !void { try host.finish(); finished.* = true; }

test "owned stream session rejects invalid fixed SFX and mismatched admission before provider use" {
    var budget = connected.Budget.init(a, 0);
    const bounded_allocator = budget.allocator();
    defer if (budget.used.load(.acquire) != 0) @panic("startup validation leaked requested bytes");
    const bytes = try f.buildPlain(bounded_allocator);
    defer bounded_allocator.free(bytes);
    const admission = try f.admissionFromBank(bounded_allocator, bytes);
    const finite = [_]f32{0.25};
    try t.expectError(error.InvalidArgument, h.Session.create(bounded_allocator, h.configuration, admission, .{ .event_id = 0, .mono_48k_samples = &finite }));
    try t.expectError(error.InvalidArgument, h.Session.create(bounded_allocator, h.configuration, admission, .{ .event_id = h.event_id, .mono_48k_samples = &.{} }));
    const invalid = [_]f32{std.math.nan(f32)};
    try t.expectError(error.InvalidArgument, h.Session.create(bounded_allocator, h.configuration, admission, .{ .event_id = h.event_id, .mono_48k_samples = &invalid }));
    const huge = try bounded_allocator.alloc(f32, 48_001);
    defer bounded_allocator.free(huge);
    @memset(huge, 0);
    try t.expectError(error.InvalidArgument, h.Session.create(bounded_allocator, h.configuration, admission, .{ .event_id = h.event_id, .mono_48k_samples = huge }));
    var wrong = admission;
    wrong.voice.platform_hash[0] ^= 1;
    // No provider is supplied or invoked during construction. This is an actual
    // admission identity error, not a fabricated wrong audio-format test.
    try t.expectError(error.ProfileMismatch, h.Session.create(bounded_allocator, h.configuration, wrong, .{ .event_id = h.event_id, .mono_48k_samples = &finite }));
}

test "owned stream session preserves one context through plain stream SFX plain with independent PCM" {
    const host = try Host.create();
    var finished = false;
    defer if (!finished) host.cleanup();
    var plain_oracle = try f.Oracle.init(host.allocator, host.plain);
    var plain_oracle_live = true;
    defer if (plain_oracle_live) plain_oracle.deinit();
    var stream_oracle = try f.Oracle.init(host.allocator, host.stream);
    var stream_oracle_live = true;
    defer if (stream_oracle_live) stream_oracle.deinit();
    try host.load();
    try host.start();
    try host.pcm(&plain_oracle, null);
    const initial = try host.session.bindingIdentity();
    const sfx_start = (try host.session.status()).frame;
    const sfx = try host.session.postEvent(h.event_id);
    try t.expectError(error.ResourceLimitExceeded, host.session.postEvent(h.event_id));
    try t.expect((try host.session.pollCompletion()) == null);
    try t.expect((try host.session.status()).sfx_credit_held);
    try host.pcm(&plain_oracle, sfx_start);
    try host.stop();
    const previous = try host.unload();
    try t.expectEqualDeep(initial, previous);
    // Ordinary Music instance completions cannot return the distinct SFX credit.
    try host.drainCompletions();
    try t.expect(host.completion_count >= 4);
    try t.expectEqual(@as(usize, 0), host.completionCount(sfx));
    try t.expect((try host.session.status()).sfx_credit_held);
    const streamed = try host.commit(previous, true);
    try t.expectError(error.StaleAssetGeneration, host.session.start(initial.bank, f.state));
    const stream_identity = try host.session.bindingIdentity();
    try t.expect(stream_identity.transport_epoch > previous.transport_epoch);
    try host.start();
    try host.pcm(&stream_oracle, sfx_start);
    try host.session.stopEvent(sfx);
    for (0..8) |_| {
        try host.step();
        try host.drainCompletions();
        if (!(try host.session.status()).sfx_credit_held) break;
    }
    try t.expectEqual(@as(usize, 1), host.completionCount(sfx));
    try t.expectError(error.InvalidHandle, host.session.stopEvent(sfx));
    try host.pcm(&stream_oracle, null);
    try host.stop();
    const stream_old = try host.unload();
    try t.expectEqualDeep(stream_identity, stream_old);
    try host.provider.expectReturned();
    try t.expectEqual(@as(usize, 4), host.actual.counts.opened);
    const final = try host.commit(stream_old, false);
    try t.expect(final.binding_serial > streamed.binding_serial);
    try host.start();
    try host.pcm(&plain_oracle, null);
    try t.expectEqual(@as(u64, 0), (try host.session.status()).host_completion_loss.dropped_records);
    plain_oracle.deinit();
    plain_oracle_live = false;
    stream_oracle.deinit();
    stream_oracle_live = false;
    try end(host, &finished);
}

fn failedPreparation(operation: h.Operation, attempt: usize, expected: anyerror, successful_opens: usize) !void {
    const host = try Host.create();
    var finished = false;
    defer if (!finished) host.cleanup();
    const previous = try host.initialDrained();
    host.provider.fault = .{ .operation = operation, .attempt = attempt };
    const ticket = try host.prepare(previous, true);
    try t.expectError(error.DrainPending, host.session.acknowledgeStage(ticket));
    const result = try host.waitStage();
    try t.expect(result == .failed);
    try t.expectEqual(expected, result.failed);
    var callback_failures: usize = 0;
    for (host.provider.events[0..host.provider.count]) |event| {
        if (event.operation != operation or event.failure == null) continue;
        try t.expectEqual(@as(h.V2.Error, if (operation == .read) error.SourceReadFailed else error.SourceUnavailable), event.failure.?);
        callback_failures += 1;
    }
    try t.expectEqual(@as(usize, 1), callback_failures);
    try host.provider.expectReturned();
    try t.expectEqual(successful_opens, host.actual.counts.opened);
    try t.expectError(error.ResidentTransactionBusy, host.session.prepareStream(previous, host.stream, host.provider.api()));
    try t.expectEqualDeep(result, try host.session.pollStage(ticket));
    try host.ackStage();
    host.provider.fault = null;
    _ = try host.commit(previous, true);
    try host.start();
    try end(host, &finished);
}

test "owned stream stage bind failure retains terminal credit until real cleanup and acknowledgement" {
    try failedPreparation(.bind, 1, error.SourceUnavailable, 0);
}
test "owned stream stage second open failure closes the first real token before terminal acknowledgement" {
    try failedPreparation(.open, 2, error.SourceUnavailable, 1);
}
test "owned stream stage read failure preserves acquired source through real close and unbind" {
    try failedPreparation(.read, 1, error.TruncatedContainer, 1);
}

fn retirementFailure(operation: h.Operation) !void {
    const host = try Host.create();
    var finished = false;
    defer if (!finished) host.cleanup();
    const initial = try host.initialDrained();
    _ = try host.commit(initial, true);
    try host.start();
    try host.stop();
    host.provider.fault = .{ .operation = operation, .attempt = 1 };
    const previous = try host.beginUnload();
    var observed_failure = false;
    for (0..48) |_| {
        host.step() catch |err| {
            try t.expectEqual(error.SourceCloseFailed, err);
            observed_failure = true;
            break;
        };
    }
    try t.expect(observed_failure);
    const failed_index = host.provider.count - 1;
    const failed_call = host.provider.events[failed_index];
    try t.expectEqual(operation, failed_call.operation);
    try t.expectEqual(error.SourceCloseFailed, failed_call.failure.?);
    try t.expect(host.actual.binding != null);
    if (operation == .close) try t.expectEqual(@as(usize, 4), host.actual.counts.live) else try t.expectEqual(@as(usize, 0), host.actual.counts.live);
    try t.expect((try host.session.snapshot()).bank != null);
    // No shutdown was requested: lifecycle rejection precedes resource-drain checks.
    try t.expectError(error.InvalidState, host.session.close());
    // The one-shot injection now passes the same token to the real provider.
    try host.finishUnload(previous);
    try host.provider.expectReturned();
    var exact_retry = false;
    for (host.provider.events[failed_index + 1 .. host.provider.count]) |event| {
        if (event.operation != operation) continue;
        try t.expect(event.failure == null);
        try t.expectEqualDeep(failed_call.binding, event.binding);
        try t.expectEqual(failed_call.source, event.source);
        exact_retry = true;
        break;
    }
    try t.expect(exact_retry);
    try t.expectEqual(@as(usize, if (operation == .close) 5 else 4), host.provider.attempts[@intFromEnum(h.Operation.close)]);
    try t.expectEqual(@as(usize, if (operation == .unbind) 2 else 1), host.provider.attempts[@intFromEnum(h.Operation.unbind)]);
    _ = try host.commit(previous, false);
    try end(host, &finished);
}
test "owned stream stage close failure keeps exact source and resumes actual retirement" { try retirementFailure(.close); }
test "owned stream stage unbind failure keeps binding until actual Worker retry succeeds" { try retirementFailure(.unbind); }

test "owned stream stage cancellation while Worker open is active refuses close and returns real custody" {
    const host = try Host.create();
    var finished = false;
    defer if (!finished) host.cleanup();
    const previous = try host.initialDrained();
    host.provider.pause_open = true;
    const ticket = try host.prepare(previous, true);
    const serial = try host.worker.beginOne();
    try host.provider.awaitOpen();
    try t.expectError(error.DrainPending, host.session.close());
    try host.session.cancelStage(ticket);
    try t.expect((try host.session.pollStage(ticket)) == .preparing);
    try t.expectError(error.DrainPending, host.session.acknowledgeStage(ticket));
    host.provider.released.store(true, .release);
    _ = try host.worker.finishOne(serial);
    try t.expect((try host.waitStage()) == .cancelled);
    try host.provider.expectReturned();
    try t.expectEqual(@as(usize, 1), host.actual.counts.binds);
    try t.expectEqual(@as(usize, 4), host.actual.counts.opened);
    try t.expectEqual(h.Operation.bind, host.provider.events[0].operation);
    try t.expect(host.provider.events[0].failure == null);
    const cancelled_binding = host.provider.events[0].binding;
    try host.ackStage();
    // Cancellation never adopted the streamed candidate. The last withdrawn
    // active identity is still plain, so the unchanged same-content registry
    // contract rejects that exact plain image, with a real retained result.
    const before_rejected_provider = host.actual.counts;
    const before_rejected_callbacks = host.provider.count;
    const same_ticket = try host.prepare(previous, false);
    const same_content = try host.waitStage();
    try t.expect(same_content == .failed);
    try t.expectEqual(error.SameContent, same_content.failed);
    try t.expectEqualDeep(same_content, try host.session.pollStage(same_ticket));
    try t.expectEqualDeep(before_rejected_provider, host.actual.counts);
    try t.expectEqual(before_rejected_callbacks, host.provider.count);
    try host.ackStage();
    // Retry the genuinely different streamed image, not a bypass of the
    // existing SameContent guard. Its actual provider binding must be fresh.
    host.provider.pause_open = false;
    _ = try host.commit(previous, true);
    const retry_identity = try host.session.bindingIdentity();
    try t.expect(retry_identity.bank.asset_generation > cancelled_binding.runtime_generation);
    try t.expectEqual(@as(usize, 2), host.actual.counts.binds);
    try t.expectEqual(@as(usize, 8), host.actual.counts.opened);
    try t.expect(host.actual.binding != null);
    try t.expect(host.actual.binding.?.token.runtime_generation > cancelled_binding.runtime_generation);
    try t.expect(!std.meta.eql(host.actual.binding.?.token, cancelled_binding));
    try host.start();
    {
        var oracle = try f.Oracle.init(host.allocator, host.stream);
        defer oracle.deinit();
        try host.pcm(&oracle, null);
    }
    try host.stop();
    const retry_previous = try host.unload();
    try host.provider.expectReturned();
    try t.expectEqual(@as(usize, 8), host.actual.counts.closed);
    try t.expectEqual(@as(usize, 2), host.actual.counts.unbound);
    _ = try host.commit(retry_previous, false);
    try host.start();
    {
        var oracle = try f.Oracle.init(host.allocator, host.plain);
        defer oracle.deinit();
        try host.pcm(&oracle, null);
    }
    try end(host, &finished);
}

test "owned stream provider callback rejects ordinary facade reentry but preserves atomic loss" {
    const host = try Host.create();
    var finished = false;
    defer if (!finished) host.cleanup();
    const previous = try host.initialDrained();
    host.provider.reenter = true;
    _ = try host.prepare(previous, true);
    _ = try host.worker.one();
    try t.expectEqual(error.ConcurrentControl, host.provider.reentry_status_error.?);
    try t.expectEqual(error.ConcurrentControl, host.provider.reentry_tick_error.?);
    try t.expectEqual(error.WrongThread, host.provider.reentry_close_error.?);
    try t.expect(host.provider.loss_error == null);
    try t.expectEqual(h.Session.NotifyResult.accepted, host.provider.loss_notify.?);
    try t.expect((try host.session.lossStatus()).pending);
    try t.expectEqual(h.Session.NotifyResult.coalesced, try host.session.signalLost());
    try host.session.serviceDeviceLoss(.resume_phase);
    try t.expect((try host.session.lossStatus()).lost);
    try t.expect((try host.session.lossStatus()).epoch > 1);
    // No restart is requested; accepted preparation/result remains owned until
    // genuine shutdown cancellation, Worker retirement and explicit result ack.
    try end(host, &finished);
}

test "owned stream shutdown preserves accepted stage and SFX result credits until caller consumes them" {
    // Part 1: preserve an actual Music request terminal independently of SFX
    // host completion. Nothing here manufactures or overwrites a queue record.
    {
        const host = try Host.create();
        var finished = false;
        defer if (!finished) host.cleanup();
        try host.load();
        try host.start();
        const sfx = try host.session.postEvent(h.event_id);
        const stop_ticket = try host.session.stop(host.bank.?);
        for (0..12) |_| try host.step();
        try host.beginShutdown();
        for (0..24) |_| { try host.step(); try host.drainCompletions(); }
        try t.expectEqual(@as(usize, 1), host.completionCount(sfx));
        try t.expect(!(try host.session.status()).sfx_credit_held);
        try t.expectError(error.DrainPending, host.session.close());
        var accepted: usize = 0;
        var executed: usize = 0;
        while (try host.session.pollReceipt()) |receipt| {
            try t.expectEqualDeep(stop_ticket, receipt.ticket);
            switch (receipt.event) {
                .accepted => accepted += 1,
                .terminal => |terminal| { try t.expect(terminal == .executed); executed += 1; },
            }
        }
        try t.expectEqual(@as(usize, 1), accepted);
        try t.expectEqual(@as(usize, 1), executed);
        const drained = try host.session.shutdownStatus();
        try t.expect(drained.control_drained and drained.active_music_groups == 0 and drained.retired_music_groups == 0 and drained.sample_leases == 0 and drained.provider_sources == 0);
        try t.expect((try host.session.status()).binding.?.current == null);
        try t.expect((try host.session.pollReceipt()) == null);
        try t.expect((try host.session.pollCompletion()) == null);
        // With the ordinary shutdown/results already drained, a fresh atomic
        // loss remains a distinct blocker, not an SFX/Music terminal side effect.
        try t.expectEqual(h.Session.NotifyResult.accepted, try host.session.signalLost());
        try t.expect((try host.session.lossStatus()).pending);
        try t.expectError(error.DrainPending, host.session.close());
        try t.expect((try host.session.lossStatus()).pending);
        try host.session.serviceDeviceLoss(.resume_phase);
        try t.expect((try host.session.lossStatus()).lost);
        try t.expect((try host.session.lossStatus()).epoch > 1);
        // finish must acquire the real epoch acknowledgement through reopen;
        // this is backend loss bookkeeping, not music restart qualification.
        try end(host, &finished);
    }
    // Part 2: an accepted stage is a separate retained result slot. Shutdown
    // cannot acknowledge it for the caller, even with no Music request alive.
    {
        const host = try Host.create();
        var finished = false;
        defer if (!finished) host.cleanup();
        try host.load();
        try host.start();
        const sfx = try host.session.postEvent(h.event_id);
        try host.stop();
        const previous = try host.unload();
        const ticket = try host.prepare(previous, true);
        _ = try host.worker.one();
        try host.beginShutdown();
        const result = try host.waitStage();
        try t.expect(result == .cancelled);
        try host.provider.expectReturned();
        try t.expectError(error.DrainPending, host.session.close());
        try t.expectEqualDeep(result, try host.session.pollStage(ticket));
        try host.ackStage();
        for (0..24) |_| try host.step();
        try t.expect((try host.session.pollReceipt()) == null);
        try t.expect((try host.session.status()).sfx_credit_held);
        try t.expectEqual(@as(usize, 0), host.completionCount(sfx));
        try t.expectError(error.DrainPending, host.session.close());
        try host.drainCompletions();
        try t.expectEqual(@as(usize, 1), host.completionCount(sfx));
        try t.expect(!(try host.session.status()).sfx_credit_held);
        try end(host, &finished);
    }
}

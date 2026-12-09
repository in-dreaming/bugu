//! Proposed bounded persistent scene contract; source only until matrix approval.
const std = @import("std");
const c = @import("sme-owned-scene-cycle-connected");
const f = c.f;
const t = std.testing;
const Host = c.Host;
const bank_format = @import("sme-bank");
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
test "scene constructor rejects implicit duplicate zero bindings and large quantum without Worker" {
    try f.beginBudget();
    defer f.endBudget();
    const bytes = try f.build();
    defer f.a.free(bytes);
    const admission = try f.base.admissionFromBank(f.a, bytes);
    const zero = [_]f32{0};
    const sfx: f.Session.SfxInput = .{ .event_id = f.h.event_id, .mono_48k_samples = &zero };
    var ids = f.transition_ids;
    ids[0] = 0;
    try t.expectError(error.UnsupportedCapability, f.Session.createSceneStreamCrossfadeV1(f.a, f.config, admission, sfx, ids));
    try t.expectError(error.UnsupportedCapability, f.Session.createSceneStreamCrossfadeV2(f.a, f.config, admission, sfx, ids));
    ids = f.transition_ids;
    ids[3] = ids[0];
    try t.expectError(error.UnsupportedCapability, f.Session.createSceneStreamCrossfadeV1(f.a, f.config, admission, sfx, ids));
    try t.expectError(error.UnsupportedCapability, f.Session.createSceneStreamCrossfadeV2(f.a, f.config, admission, sfx, ids));
    const Binding = @typeInfo(@TypeOf(f.config.crossfade.bindings)).pointer.child;
    const implicit = [_]Binding{.{ .transition_id = f.transition_ids[0], .curve = .linear }};
    var already_bound = f.config;
    already_bound.crossfade = .{ .bindings = &implicit };
    try t.expectError(error.UnsupportedCapability, f.Session.createSceneStreamCrossfadeV1(f.a, already_bound, admission, sfx, f.transition_ids));
    try t.expectError(error.UnsupportedCapability, f.Session.createSceneStreamCrossfadeV2(f.a, already_bound, admission, sfx, f.transition_ids));
    var config = f.config;
    config.quantum_frames = 512;
    try t.expectError(error.UnsupportedCapability, f.Session.createSceneStreamCrossfadeV1(f.a, config, admission, sfx, f.transition_ids));
    try t.expectError(error.UnsupportedCapability, f.Session.createSceneStreamCrossfadeV2(f.a, config, admission, sfx, f.transition_ids));
}
test "scene nonfixed selector and disconnected cycles reject before provider bind on one Worker" {
    try f.beginBudget();
    defer f.endBudget();
    const host = try Host.createVariant(true, .sequence_selector);
    var finished = false;
    defer if (!finished) host.cleanup();
    const ticket = try host.session.loadDirectStreamCrossfade(host.bytes, host.provider.api());
    host.load_ticket = ticket;
    try failedLoad(host, ticket, .unsupported_capability);
    const invalid = try f.buildVariant(.noncycle);
    defer f.a.free(invalid);
    const second = try host.session.loadDirectStreamCrossfade(invalid, host.provider.api());
    host.load_ticket = second;
    try failedLoad(host, second, .unsupported_capability);
    try t.expectEqual(@as(usize, 0), host.actual.counts.binds);
    try t.expectEqual(@as(usize, 0), host.actual.counts.opened);
    try finish(host, &finished);
}
test "one persistent scene owner traverses two full cycles and every original-cursor6000frame fade" {
    try f.beginBudget();
    defer f.endBudget();
    const host = try Host.create(true);
    var finished = false;
    defer if (!finished) host.cleanup();
    var oracle = try f.Oracle.init(host.bytes);
    defer oracle.deinit();
    try host.load();
    const bank = host.bank.?;
    var entry = (try host.start()).effective_frame;
    _ = try host.settled();
    for (0..8) |edge| {
        const source = edge % 4;
        const target = (edge + 1) % 4;
        const ticket = try host.session.requestSceneState(bank, f.states[target]);
        const terminal = try host.wait(ticket);
        try t.expect(terminal == .executed);
        const onset = terminal.executed.effective_frame;
        try t.expectEqual(entry + f.exit_frame, onset);
        try t.expect(!(try host.session.sceneProgress(bank)).settled);
        const settled = try host.settled();
        try t.expectEqual(f.states[target], settled.state);
        try t.expectEqual(f.segments[target].value(), settled.segment);
        try t.expect(settled.render_frame >= onset + f.fade_frames);
        try host.renderTo(onset + f.fade_frames + 1024);
        // The previous edge already compared its complete overlap. This
        // source becomes full-gain only after that outgoing tail has ended.
        const stable_first = entry + (if (edge == 0) @as(u64, 1024) else f.fade_frames);
        try oracle.expectTransition(host.pcm[0 .. host.frames * 2], source, target, entry, onset, stable_first, onset + f.fade_frames + 512);
        try t.expectEqualDeep(bank, (try host.session.bindingIdentity()).bank);
        try t.expectEqual(@as(usize, 16), host.actual.counts.opened);
        entry = onset;
    }
    try t.expectEqual(@as(u32, 8), host.peak_instances);
    try t.expectEqual(@as(u32, 8), host.peak_windows);
    try t.expectEqual(f.states[0], (try host.session.sceneProgress(bank)).state);
    try finish(host, &finished);
}
test "scene identity illegal jump and old profile APIs cannot bypass actual source proof" {
    try f.beginBudget();
    defer f.endBudget();
    const host = try Host.create(true);
    var finished = false;
    defer if (!finished) host.cleanup();
    try host.load();
    try t.expectError(error.InvalidState, host.session.requestSceneState(host.bank.?, f.states[1]));
    _ = try host.start();
    _ = try host.settled();
    var wrong = host.bank.?;
    wrong.context += 1;
    try t.expectError(error.WrongContext, host.session.requestSceneState(wrong, f.states[1]));
    wrong = host.bank.?;
    wrong.asset_generation += 1;
    try t.expectError(error.StaleAssetGeneration, host.session.requestSceneState(wrong, f.states[1]));
    try t.expectError(error.InvalidState, host.session.requestSceneState(host.bank.?, f.states[2]));
    try t.expectError(error.InvalidState, host.session.requestSceneState(host.bank.?, f.states[0]));
    try t.expectError(error.UnsupportedCapability, host.session.requestStreamCrossfadeState(host.bank.?, f.states[1]));
    try t.expectError(error.UnsupportedCapability, host.session.setStreamCrossfadeContextBool(host.bank.?, @enumFromInt(1), true));
    try t.expectEqual(f.states[0], (try host.session.sceneProgress(host.bank.?)).state);
    try finish(host, &finished);
}
test "queued scene and onset terminal remain Busy until actual outgoing windows retire" {
    try f.beginBudget();
    defer f.endBudget();
    const host = try Host.create(true);
    var finished = false;
    defer if (!finished) host.cleanup();
    try host.load();
    _ = try host.start();
    _ = try host.settled();
    const first = try host.session.requestSceneState(host.bank.?, f.states[1]);
    try t.expect(!(try host.session.sceneProgress(host.bank.?)).settled);
    try t.expectError(error.RequestInProgress, host.session.requestSceneState(host.bank.?, f.states[1]));
    try t.expect((try host.wait(first)) == .executed);
    try t.expectError(error.RequestInProgress, host.session.requestSceneState(host.bank.?, f.states[2]));
    _ = try host.settled();
    const next = try host.session.requestSceneState(host.bank.?, f.states[2]);
    try t.expect((try host.wait(next)) == .executed);
    _ = try host.settled();
    try finish(host, &finished);
}
test "queued stop and shutdown reject competing scene requests and return queued ticket exactly once" {
    try f.beginBudget();
    defer f.endBudget();
    const host = try Host.create(true);
    var finished = false;
    defer if (!finished) host.cleanup();
    try host.load();
    _ = try host.start();
    _ = try host.settled();
    const stop = try host.session.stop(host.bank.?);
    try t.expect(!(try host.session.sceneProgress(host.bank.?)).settled);
    try t.expectError(error.RequestInProgress, host.session.requestSceneState(host.bank.?, f.states[1]));
    try t.expect((try host.wait(stop)) == .executed);
    try host.stopped();
    _ = try host.start();
    _ = try host.settled();
    const queued = try host.session.requestSceneState(host.bank.?, f.states[1]);
    try host.session.beginShutdown();
    try host.collect();
    const terminal = try host.wait(queued);
    try t.expect(terminal == .rejected);
    try t.expectError(error.RuntimeStopped, host.session.requestSceneState(host.bank.?, f.states[1]));
    try finish(host, &finished);
}
test "scene sixteenth source open failure returns fifteen genuine handles" {
    try f.beginBudget();
    defer f.endBudget();
    const host = try Host.create(true);
    var finished = false;
    defer if (!finished) host.cleanup();
    host.provider.inner.fault = .{ .operation = .open, .attempt = 16 };
    const ticket = try host.session.loadDirectStreamCrossfade(host.bytes, host.provider.api());
    host.load_ticket = ticket;
    try failedLoad(host, ticket, .source_unavailable);
    try t.expectEqual(@as(usize, 15), host.actual.counts.opened);
    try t.expectEqual(@as(usize, 15), host.actual.counts.closed);
    try t.expectEqual(@as(usize, 0), host.actual.counts.live);
    try host.provider.inner.expectReturned();
    try finish(host, &finished);
}
test "preonset cancel drains then explicit fresh initial start recovers without claiming continuous retry" {
    try f.beginBudget();
    defer f.endBudget();
    const host = try Host.create(true);
    var finished = false;
    defer if (!finished) host.cleanup();
    try host.load();
    _ = try host.start();
    _ = try host.settled();
    const target = try host.session.requestSceneState(host.bank.?, f.states[1]);
    try host.pending();
    const stop = try host.session.stop(host.bank.?);
    try t.expect((try host.wait(stop)) == .executed);
    const cancelled = (try host.pair(target)) orelse return error.MissingCancelledTerminal;
    try t.expect(cancelled == .rejected);
    try t.expectEqual(.cancelled, cancelled.rejected);
    try host.stopped();
    _ = try host.start();
    _ = try host.settled();
    const retry = try host.session.requestSceneState(host.bank.?, f.states[1]);
    try t.expect((try host.wait(retry)) == .executed);
    _ = try host.settled();
    try finish(host, &finished);
}
test "actual selected target read failure preserves source and returns prepared windows" {
    try f.beginBudget();
    defer f.endBudget();
    const host = try Host.create(true);
    var finished = false;
    defer if (!finished) host.cleanup();
    var oracle = try f.Oracle.init(host.bytes);
    defer oracle.deinit();
    try host.load();
    const initial = try host.start();
    _ = try host.settled();
    try t.expect(host.provider.target_last != null);
    host.provider.fail_target_once = true;
    const ticket = try host.session.requestSceneState(host.bank.?, f.states[1]);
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
    const settled = try host.settled();
    try t.expectEqual(f.states[0], settled.state);
    try t.expectEqual(@as(u32, 4), settled.window_count);
    try host.renderTo(host.frames + 2048);
    try oracle.expectStable(host.pcm[0 .. host.frames * 2], 0, initial.effective_frame, initial.effective_frame + 1024, host.frames);
    try finish(host, &finished);
}

test "scene V1 still rejects reduced layer topology before provider binding" {
    try f.beginBudget();
    defer f.endBudget();
    const host = try Host.createVariant(true, .bounded_mixed);
    var finished = false;
    defer if (!finished) host.cleanup();
    const ticket = try host.session.loadDirectStreamCrossfade(host.bytes, host.provider.api());
    host.load_ticket = ticket;
    try failedLoad(host, ticket, .unsupported_capability);
    try t.expectEqual(@as(usize, 0), host.actual.counts.binds);
    try t.expectEqual(@as(usize, 0), host.actual.counts.opened);
    try finish(host, &finished);
}

test "scene V2 rejects duplicate active sound references before provider binding" {
    try f.beginBudget();
    defer f.endBudget();
    const host = try Host.createBounded(.bounded_duplicate);
    var finished = false;
    defer if (!finished) host.cleanup();
    const ticket = try host.session.loadDirectStreamCrossfade(host.bytes, host.provider.api());
    host.load_ticket = ticket;
    try failedLoad(host, ticket, .unsupported_capability);
    try t.expectEqual(@as(usize, 0), host.actual.counts.binds);
    try t.expectEqual(@as(usize, 0), host.actual.counts.opened);
    try finish(host, &finished);
}

test "scene V2 mixed and minimum active counts traverse a cycle and return all sixteen sources" {
    for ([_]f.Variant{ .bounded_mixed, .bounded_minimum }) |variant| {
        try f.beginBudget();
        defer f.endBudget();
        const host = try Host.createBounded(variant);
        var finished = false;
        defer if (!finished) host.cleanup();
        var oracle = try f.Oracle.init(host.bytes);
        defer oracle.deinit();
        try host.load();
        const bank = host.bank.?;
        var entry = (try host.start()).effective_frame;
        _ = try host.settled();
        for (0..4) |edge| {
            const target = (edge + 1) % 4;
            const ticket = try host.session.requestSceneState(bank, f.states[target]);
            try t.expectError(error.RequestInProgress, host.session.requestSceneState(bank, f.states[target]));
            const terminal = try host.wait(ticket);
            try t.expect(terminal == .executed);
            try t.expectEqual(entry + f.exit_frame, terminal.executed.effective_frame);
            try t.expect(!(try host.session.sceneProgress(bank)).settled);
            const progress = try host.settled();
            try t.expectEqual(f.states[target], progress.state);
            try t.expectEqual(host.layer_counts[target], progress.window_count);
            try t.expectEqual(@as(usize, 16), host.actual.counts.opened);
            try host.renderTo(terminal.executed.effective_frame + f.fade_frames + 512);
            const first = entry + (if (edge == 0) @as(u64, 1024) else f.fade_frames);
            try oracle.expectTransition(host.pcm[0..host.frames * 2], edge, target, entry, terminal.executed.effective_frame, first, terminal.executed.effective_frame + f.fade_frames + 512);
            entry = terminal.executed.effective_frame;
        }
        const expected_peak: u32 = if (variant == .bounded_mixed) 7 else 2;
        try t.expectEqual(expected_peak, host.peak_instances);
        try t.expectEqual(expected_peak, host.peak_windows);
        const stop = try host.session.stop(bank);
        try t.expect((try host.wait(stop)) == .executed);
        try host.stopped();
        try finish(host, &finished);
    }
}


test "scene V2 rejects five active layers even within sixteen total before provider binding" {
    try f.beginBudget();
    defer f.endBudget();
    const host = try Host.createBounded(.bounded_five);
    var finished = false;
    defer if (!finished) host.cleanup();
    const ticket = try host.session.loadDirectStreamCrossfade(host.bytes, host.provider.api());
    host.load_ticket = ticket;
    try failedLoad(host, ticket, .unsupported_capability);
    try t.expectEqual(@as(usize, 0), host.actual.counts.binds);
    try t.expectEqual(@as(usize, 0), host.actual.counts.opened);
    try finish(host, &finished);
}

test "scene V2 rejects a gap in active layer ranges before provider binding" {
    try f.beginBudget();
    defer f.endBudget();
    const host = try Host.createBounded(.bounded_gap);
    var finished = false;
    defer if (!finished) host.cleanup();
    const ticket = try host.session.loadDirectStreamCrossfade(host.bytes, host.provider.api());
    host.load_ticket = ticket;
    try failedLoad(host, ticket, .unsupported_capability);
    try t.expectEqual(@as(usize, 0), host.actual.counts.binds);
    try t.expectEqual(@as(usize, 0), host.actual.counts.opened);
    try finish(host, &finished);
}

test "scene bank boundary rejects empty overlapping out of range and wrong layer backreferences" {
    try f.beginBudget();
    defer f.endBudget();
    const bytes = try f.buildVariant(.bounded_mixed);
    defer f.a.free(bytes);
    var loaded = try bank_format.MusicBank.load(f.a, bytes);
    defer loaded.deinit();
    var segments = loaded.tables.segments[0..4].*;
    var layers = loaded.tables.layers[0..10].*;
    var ir: bank_format.schema.ValidatedIR = .{ .metadata = loaded.metadata, .tables = loaded.tables };
    ir.tables.segments = &segments;
    ir.tables.layers = &layers;
    segments[0].layers.count = 0;
    try t.expectError(error.InvalidMusicGraph, bank_format.validateIR(f.a, ir));
    segments = loaded.tables.segments[0..4].*;
    segments[1].layers.first = 0;
    try t.expectError(error.InvalidReference, bank_format.validateIR(f.a, ir));
    segments = loaded.tables.segments[0..4].*;
    segments[3].layers.first = 10;
    try t.expectError(error.InvalidReference, bank_format.validateIR(f.a, ir));
    segments = loaded.tables.segments[0..4].*;
    layers[0].segment = 1;
    try t.expectError(error.InvalidReference, bank_format.validateIR(f.a, ir));
}

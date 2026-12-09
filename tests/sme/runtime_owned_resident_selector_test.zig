//! Eight new bounded cases; source candidate, not executed.
const f = @import("sme-owned-resident-selector-fixture");
const t = f.t;
const music = f.music;
const Host = f.Host;
fn done(host: *Host, finished: *bool) !void { try host.finish(); finished.* = true; }

test "opaque resident bool context during Playing does not switch until state request chooses actual PCM" {
    try f.beginBudget();
    defer f.endBudget();
    for ([_]bool{ false, true }) |enabled| {
        const host = try Host.create();
        var finished = false;
        defer if (!finished) host.cleanup();
        try host.start();
        const identity = try host.session.bindingIdentity();
        try host.boolean(enabled);
        try host.step();
        try t.expectEqual(f.context.segment_source, (try host.session.snapshot()).committed_segment);
        try host.selected(enabled);
        try t.expectEqualDeep(identity.bank, (try host.session.bindingIdentity()).bank);
        try done(host, &finished);
    }
}
test "opaque resident Ready context is control applied and does not allocate a music voice" {
    try f.beginBudget();
    defer f.endBudget();
    const host = try Host.create();
    var finished = false;
    defer if (!finished) host.cleanup();
    try t.expectError(error.InvalidState, host.session.requestResidentState(host.bank, f.context.state_target));
    try t.expect((try host.session.pollReceipt()) == null);
    // The refused ordinary state call must not consume ticket 1.
    const first = try host.session.setResidentContextBool(host.bank, f.context.keys[0], true);
    try t.expectEqual(@as(u64, 1), first.request_id);
    try host.tick();
    const applied = try host.pair(first);
    try t.expect(applied == .control_applied);
    const d = try host.session.shutdownStatus();
    try t.expectEqual(@as(u32, 0), d.active_music_groups + d.live_instances + d.pending_plans);
    try host.beginCapture();
    try host.step();
    host.keep_capture = false;
    for (host.capture[0..host.captured]) |sample| try t.expectEqual(@as(f32, 0), sample);
    try done(host, &finished);
}
test "opaque resident malformed IDs wrong context and stale generation consume no ticket" {
    try f.beginBudget();
    defer f.endBudget();
    const host = try Host.create();
    var finished = false;
    defer if (!finished) host.cleanup();
    try t.expectError(error.InvalidState, host.session.setResidentContextBool(host.bank, @enumFromInt(0), true));
    try t.expectError(error.InvalidState, host.session.requestResidentState(host.bank, @enumFromInt(0)));
    var wrong = host.bank;
    wrong.context += 1;
    try t.expectError(error.WrongContext, host.session.setResidentContextBool(wrong, f.context.keys[0], true));
    try t.expectError(error.WrongContext, host.session.requestResidentState(wrong, f.context.state_target));
    wrong = host.bank;
    wrong.asset_generation += 1;
    try t.expectError(error.StaleAssetGeneration, host.session.setResidentContextBool(wrong, f.context.keys[0], true));
    try t.expectError(error.StaleAssetGeneration, host.session.requestResidentState(wrong, f.context.state_target));
    try t.expect((try host.session.pollReceipt()) == null);
    const ticket = try host.session.setResidentContextBool(host.bank, f.context.keys[0], true);
    try t.expectEqual(@as(u64, 1), ticket.request_id);
    try host.tick();
    try t.expect((try host.pair(ticket)) == .control_applied);
    try done(host, &finished);
}
test "opaque resident unknown context and authored wrong type retain accepted rejected terminal semantics" {
    try f.beginBudget();
    defer f.endBudget();
    const host = try Host.create();
    var finished = false;
    defer if (!finished) host.cleanup();
    const keys = [_]music.MusicContextId{ music.MusicContextId.fromName("missing-owned-key") catch unreachable, f.context.keys[1] };
    const before = try host.session.snapshot();
    for (keys) |key| {
        const ticket = try host.session.setResidentContextBool(host.bank, key, true);
        try t.expectError(error.InvalidMusicGraph, host.tick());
        const terminal = try host.pair(ticket);
        try t.expect(terminal == .rejected);
        try t.expectEqual(.invalid_bank, terminal.rejected);
        try t.expectEqual(before.committed_segment, (try host.session.snapshot()).committed_segment);
        try t.expectEqual(before.transport_epoch, (try host.session.snapshot()).transport_epoch);
    }
    try host.start();
    try host.boolean(true);
    try host.selected(true);
    try done(host, &finished);
}
test "opaque resident Busy context preserves the original pending state ticket and selection" {
    try f.beginBudget();
    defer f.endBudget();
    const host = try Host.create();
    var finished = false;
    defer if (!finished) host.cleanup();
    try host.start();
    try host.boolean(true);
    const original = try host.session.requestResidentState(host.bank, f.context.state_target);
    try host.tick();
    const accepted = (try host.session.pollReceipt()) orelse return error.MissingAccepted;
    try t.expectEqualDeep(original, accepted.ticket);
    try t.expect(accepted.event == .accepted);
    try t.expect((try host.session.snapshot()).pending);
    const rejected = try host.session.setResidentContextBool(host.bank, f.context.keys[0], false);
    try host.tick();
    const busy = try host.pair(rejected);
    try t.expect(busy == .rejected);
    try t.expectEqual(.request_in_progress, busy.rejected);
    try t.expectEqual(@as(u32, 1), (try host.session.shutdownStatus()).in_flight_requests);
    var executed = false;
    for (0..32) |_| {
        try host.step();
        if (try host.session.pollReceipt()) |receipt| {
            try t.expectEqualDeep(original, receipt.ticket);
            try t.expect(receipt.event == .terminal and receipt.event.terminal == .executed);
            executed = true;
            break;
        }
    }
    try t.expect(executed);
    try t.expectEqual(f.context.segment_high, (try host.session.snapshot()).committed_segment);
    try t.expect((try host.session.pollReceipt()) == null);
    // The rejected false must not silently change future selector context.
    // A real stop/drain followed by a fresh start re-reads the selector; PCM
    // checks are independent of the previously committed high-segment token.
    const stopped = try host.terminal(try host.session.stop(host.bank));
    try t.expect(stopped == .executed);
    var drained = false;
    for (0..32) |_| {
        const status = try host.session.shutdownStatus();
        if (status.active_music_groups == 0 and status.retired_music_groups == 0 and status.pending_plans == 0) { drained = true; break; }
        try host.step();
    }
    try t.expect(drained);
    try host.beginCapture();
    try host.selectedTicket(try host.session.start(host.bank, f.context.state_target), true);
    try done(host, &finished);
}
const WrongThread = struct {
    host: *Host,
    context_error: ?anyerror = null,
    state_error: ?anyerror = null,
    fn run(self: *WrongThread) void {
        _ = self.host.session.setResidentContextBool(self.host.bank, f.context.keys[0], true) catch |err| blk: { self.context_error = err; break :blk undefined; };
        _ = self.host.session.requestResidentState(self.host.bank, f.context.state_target) catch |err| blk: { self.state_error = err; break :blk undefined; };
    }
};
test "opaque resident new entrypoints preserve control thread ownership" {
    try f.beginBudget();
    defer f.endBudget();
    const host = try Host.create();
    var finished = false;
    defer if (!finished) host.cleanup();
    var other: WrongThread = .{ .host = host };
    const thread = try f.h.std.Thread.spawn(.{}, WrongThread.run, .{&other});
    thread.join();
    try t.expectEqual(error.WrongThread, other.context_error.?);
    try t.expectEqual(error.WrongThread, other.state_error.?);
    try t.expect((try host.session.pollReceipt()) == null);
    try done(host, &finished);
}
test "opaque resident queued context shutdown owns one accepted and stopped terminal" {
    try f.beginBudget();
    defer f.endBudget();
    const host = try Host.create();
    var finished = false;
    defer if (!finished) host.cleanup();
    const ticket = try host.session.setResidentContextBool(host.bank, f.context.keys[0], true);
    try host.session.beginShutdown();
    try host.tick();
    const terminal = try host.pair(ticket);
    try t.expect(terminal == .rejected);
    try t.expectEqual(.runtime_stopped, terminal.rejected);
    try t.expectError(error.RuntimeStopped, host.session.setResidentContextBool(host.bank, f.context.keys[0], false));
    try t.expectError(error.RuntimeStopped, host.session.requestResidentState(host.bank, f.context.state_target));
    try done(host, &finished);
}
test "opaque resident-only entries reject the existing bounded stream stage before ticket admission" {
    try f.beginBudget();
    defer f.endBudget();
    const host = try f.connected.Host.create();
    var finished = false;
    defer if (!finished) host.cleanup();
    const prior = try host.initialDrained();
    _ = try host.commit(prior, true);
    try host.start();
    const before = try host.session.snapshot();
    try t.expectError(error.UnsupportedCapability, host.session.setResidentContextBool(host.bank.?, f.context.keys[0], true));
    try t.expectError(error.UnsupportedCapability, host.session.requestResidentState(host.bank.?, f.stream.state));
    try t.expect((try host.session.pollReceipt()) == null);
    try t.expectEqual(before.render_frame, (try host.session.snapshot()).render_frame);
    try t.expectEqual(before.transport_epoch, (try host.session.snapshot()).transport_epoch);
    try host.finish();
    finished = true;
}

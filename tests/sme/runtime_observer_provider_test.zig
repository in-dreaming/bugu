//! Observer lifetime implementation witness on actual streaming Worker teardown.
const std = @import("std");
const f = @import("sme-runtime-provider-drain-fixture");
const o = f.music.RuntimeObserverV1;
const bridge = f.music.RuntimeDebugBridgeV1;
const t = f.t;
const a = f.a;

fn startStreaming(host: *f.Host, provider: *f.Provider, bytes: []const u8) !void {
    const load = try host.owner.loadBankWithSources(bytes, provider.api());
    try host.completeLoad(load);
    const start = try host.owner.start(host.bank_ref.?, f.base.state_calm);
    var phase: ?f.Terminal = null;
    for (0..80) |_| {
        for (0..4) |_| _ = try host.owner.workerOneV1();
        try host.pump();
        phase = try host.terminal(start);
        if (phase != null) break;
        try host.advance(64);
    }
    try t.expect(phase != null and phase.? == .executed);
    try t.expect(provider.reads > 0);
    const begin = try host.begin(901);
    const sfx = try host.sfx();
    for (0..4) |_| _ = try host.owner.workerOneV1();
    try host.pump();
    const pcm = try host.render(600);
    defer a.free(pcm);
    try t.expect(f.peak(pcm) > 0);
    try host.expectSfx(sfx);
    try t.expect((try host.owner.duckLifetimeV1(begin)).begin_phase != null);
}

test "observer full queue closes only after real late Worker cancellation and provider release" {
    var built = try f.build(.{ .streaming = true });
    defer built.deinit();
    const host = try f.Host.create();
    var provider = try f.Provider.init(host, built.bytes);
    defer { host.dispose(); provider.deinit(); }
    const debug = try bridge.Host.create(a, try bridge.Host.requiredBytes());
    defer debug.destroy() catch unreachable;
    const handle = try host.owner.subscribeObserverV1(debug.storage);
    try debug.adopt(handle);
    // Leave every debug publication unread, including all bootstrap and policy
    // facts. The sole real owner must still acquire its scheduler/Worker receipts.
    try startStreaming(host, &provider, built.bytes);
    try host.owner.shutdown();
    try host.pump();
    _ = try host.owner.workerOneV1();
    try host.advance(64);
    try host.pump();
    try t.expectError(error.DrainPending, host.owner.destroyQuiescent());
    try t.expect(host.owner.control_torn_down);
    try t.expect(debug.storage.usage().publisher_attached);
    const service = host.owner.generation.?.service.?;
    var pending: usize = 0;
    for (service.slots) |*slot| if (slot.occupied and slot.pending_job != null) { pending += 1; };
    try t.expect(pending > 0);
    const frame = host.renderer.renderFrame();
    const calls = host.renderer.callObservation().sequence;
    const accepted = service.accepted_count;
    for (0..pending) |_| try t.expect(try host.owner.workerOneV1());
    try t.expectError(error.DrainPending, host.owner.destroyQuiescent());
    try t.expectEqual(@as(u64, pending), service.accepted_count - accepted);
    try t.expect(debug.storage.usage().publisher_attached);
    try t.expectEqual(@as(u32, 0), provider.closes);
    for (0..4) |_| try t.expect(try host.owner.workerOneV1());
    try t.expectEqual(provider.opens, provider.closes);
    const report = try host.owner.destroyQuiescent();
    host.live = false;
    try t.expectEqual(@as(u64, 0), report.sample_leases);
    try t.expectEqual(@as(u64, 0), report.live_instances);
    try t.expectEqual(frame, host.renderer.renderFrame());
    try t.expectEqual(calls, host.renderer.callObservation().sequence);
    try t.expect(!debug.storage.usage().publisher_attached);
    var final: ?o.Footer = null;
    while (final == null) switch (try debug.poll()) {
        .empty => return error.MissingCloseFooter,
        .frame => {},
        .closed => |footer| final = footer,
    };
    try t.expectEqual(.runtime_destroyed, final.?.reason);
    try t.expect(final.?.loss.dropped_publications > 0);
    try t.expect(final.?.canonical_history_incomplete);
    try t.expectEqual(frame, final.?.last_status.render_frame);
    try t.expectEqual(@as(u64, 0), final.?.last_status.outstanding_sample_leases);
    try t.expectEqualDeep(final.?, (try debug.poll()).closed);
}

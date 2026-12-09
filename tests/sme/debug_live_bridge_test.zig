//! Actual runtime -> host bridge -> tooling receiver consumer, source-only gate.
const std = @import("std");
const f = @import("sme-runtime-v1-fixture");
const music = @import("music");
const model = @import("sme-debug-model");
const o = music.RuntimeObserverV1;
const bridge = music.RuntimeDebugBridgeV1;
const t = std.testing;
const a = t.allocator;

test "debug live model owns actual subscription copies and terminal footer beyond runtime lifetime" {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    var live = true;
    var host_owner: ?*bridge.Host = null;
    // Failure cleanup follows actual ownership: runtime closes its publisher
    // before the host may release storage. Preserve the original test error.
    defer {
        if (live) run.finish() catch |err| {
            std.debug.print("live bridge secondary runtime cleanup: {s}\n", .{@errorName(err)});
        };
        if (host_owner) |pending_host| {
            if (pending_host.storage.usage().publisher_attached) {
                std.debug.print("live bridge cleanup retained host allocation: publisher still attached\n", .{});
            } else {
                pending_host.destroy() catch |err| {
                    std.debug.print("live bridge secondary host cleanup retained allocation: {s}\n", .{@errorName(err)});
                };
            }
        }
    }
    const host = try bridge.Host.create(a, try bridge.Host.requiredBytes());
    host_owner = host;
    var stage: []const u8 = "subscribe";
    errdefer |err| std.debug.print("live bridge primary error at {s}: {s}\n", .{ stage, @errorName(err) });
    const handle = try run.owner.subscribeObserverV1(host.storage);
    stage = "adopt";
    try host.adopt(handle);
    stage = "create view";
    const view = try model.LiveModel.create(a, handle, @sizeOf(model.LiveModel));
    defer view.destroy();
    stage = "initial frame";
    try t.expect((try host.poll()) == .frame);
    stage = "initial accept";
    try view.accept(&host.frame);
    const initial = view.latest.?;
    stage = "load";
    try run.load();
    // Load publishes three status copies. Consume them before requesting music;
    // the LiveModel deliberately retains its independent initial owned copy.
    stage = "drain load status copies";
    for (0..o.publication_capacity) |_| {
        try t.expect((try host.poll()) == .frame);
        try t.expectEqual(@as(u32, 0), host.frame.header.record_count);
    }
    try t.expect((try host.poll()) == .empty);
    stage = "start";
    _ = try run.start();
    // The receiver retains its own copy while the bridge replaces its buffer.
    stage = "retained initial copy";
    try t.expectEqualDeep(initial, view.latest.?);
    var copied: usize = 0;
    stage = "drain copied frames";
    while (true) switch (try host.poll()) {
        .empty => break,
        .closed => return error.UnexpectedClosed,
        .frame => { try view.accept(&host.frame); copied += view.latest.?.record_count; },
    };
    stage = "copied records greater than zero";
    try t.expect(copied > 0);
    stage = "recompute remains unavailable";
    try t.expectEqual(.unavailable, view.recomputeState());
    stage = "duplicate frame rejection";
    try t.expectError(error.InvalidOrder, view.accept(&host.frame));
    stage = "normal runtime finish";
    try run.finish();
    live = false;
    stage = "drain closure";
    while (view.footer == null) switch (try host.poll()) {
        .empty => return error.MissingCloseFooter,
        .frame => try view.accept(&host.frame),
        .closed => |footer| try view.close(footer),
    };
    stage = "terminal footer reason";
    try t.expectEqual(.runtime_destroyed, view.footer.?.reason);
    stage = "recording remains incomplete";
    try t.expect(!view.latest.?.sections.complete_recording);
    stage = "repeated footer";
    try view.close((try host.poll()).closed);
    stage = "closed receiver rejection";
    try t.expectError(error.RuntimeClosed, view.accept(&host.frame));
    stage = "normal host destroy";
    try host.destroy();
    host_owner = null;
}

test "debug live receiver rejects malformed copied frames without mutating the accepted view" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    const host = try bridge.Host.create(a, try bridge.Host.requiredBytes());
    defer host.destroy() catch unreachable;
    const handle = try run.owner.subscribeObserverV1(host.storage);
    try host.adopt(handle);
    defer run.owner.detachObserverV1(handle) catch unreachable;
    const view = try model.LiveModel.create(a, handle, @sizeOf(model.LiveModel));
    defer view.destroy();
    try t.expect((try host.poll()) == .frame);
    const original = host.frame.header;
    host.frame.header.version = 2;
    try t.expectError(error.SnapshotVersionMismatch, view.accept(&host.frame));
    host.frame.header = original;
    host.frame.header.record_count = o.record_capacity + 1;
    try t.expectError(error.InvalidLength, view.accept(&host.frame));
    host.frame.header = original;
    host.frame.header.sections.buses = true;
    try t.expectError(error.UnsupportedCapability, view.accept(&host.frame));
    host.frame.header = original;
    host.frame.header.subscription.incarnation += 1;
    try t.expectError(error.StaleObserver, view.accept(&host.frame));
    try t.expect(view.latest == null);
    host.frame.header = original;
    try view.accept(&host.frame);
    try t.expectEqualDeep(original, view.latest.?);
}

// Diagnostic reads occur only at quiescent boundaries after the serialized
// public Control calls return. They never run concurrently with a publisher.
const QueueFacts = struct {
    head: u64,
    tail: u64,
    sequence: u64,
    offered: u64,
    pending: usize,
    loss: o.Loss,
};
fn queueFacts(host: *const bridge.Host) QueueFacts {
    const storage = host.storage;
    return .{
        .head = storage.head.load(.acquire),
        .tail = storage.tail.load(.acquire),
        .sequence = storage.sequence,
        .offered = storage.record_sequence,
        .pending = storage.pending_count,
        .loss = storage.loss,
    };
}

test "debug slow consumer preserves early empty copies and reports actual later record loss in the footer" {
    const run = try f.Run.create(.{ .control_driver = .integrated });
    var live = true;
    var host_owner: ?*bridge.Host = null;
    defer {
        if (live) run.finish() catch |err| {
            std.debug.print("slow observer secondary runtime cleanup: {s}\n", .{@errorName(err)});
        };
        if (host_owner) |pending_host| {
            if (pending_host.storage.usage().publisher_attached) {
                std.debug.print("slow observer retained host allocation: publisher still attached\n", .{});
            } else {
                pending_host.destroy() catch |err| {
                    std.debug.print("slow observer secondary host cleanup retained allocation: {s}\n", .{@errorName(err)});
                };
            }
        }
    }
    const host = try bridge.Host.create(a, try bridge.Host.requiredBytes());
    host_owner = host;
    var stage: []const u8 = "subscribe";
    errdefer |err| std.debug.print("slow observer primary error at {s}: {s}\n", .{ stage, @errorName(err) });
    const handle = try run.owner.subscribeObserverV1(host.storage);
    try host.adopt(handle);
    const view = try model.LiveModel.create(a, handle, @sizeOf(model.LiveModel));
    defer view.destroy();
    try t.expect((try host.poll()) == .frame);
    try view.accept(&host.frame);
    const initial = queueFacts(host);
    try t.expectEqual(@as(usize, 3), o.publication_capacity);
    try t.expectEqual(initial.head, initial.tail);
    try t.expectEqual(@as(u64, 0), initial.offered);
    try t.expectEqual(@as(usize, 0), initial.pending);
    try t.expectEqualDeep(o.Loss{}, initial.loss);

    // This is the original a96 cadence: load, then start, with no intervening
    // debug poll, extra Control tick or Render callback.
    stage = "load fills three publication cells";
    try run.load();
    const loaded = queueFacts(host);
    std.debug.print("slow observer load: queued={d} attempts={d} offered={d} dropped_publications={d} dropped_records={d}\n", .{
        loaded.head - loaded.tail, loaded.sequence, loaded.offered, loaded.loss.dropped_publications, loaded.loss.dropped_records,
    });
    try t.expectEqual(@as(u64, 3), loaded.head - loaded.tail);
    try t.expectEqual(initial.head + 3, loaded.head);
    try t.expectEqual(initial.tail, loaded.tail);
    try t.expectEqual(initial.sequence + 3, loaded.sequence);
    try t.expectEqual(@as(u64, 0), loaded.offered);
    try t.expectEqual(@as(usize, 0), loaded.pending);
    try t.expectEqualDeep(o.Loss{}, loaded.loss);

    stage = "start records encounter the full debug queue";
    _ = try run.start();
    const started = queueFacts(host);
    std.debug.print("slow observer start: queued={d} attempts={d} offered={d} dropped_publications={d} dropped_records={d}\n", .{
        started.head - started.tail, started.sequence, started.offered, started.loss.dropped_publications, started.loss.dropped_records,
    });
    try t.expectEqual(loaded.head, started.head);
    try t.expectEqual(loaded.tail, started.tail);
    try t.expectEqual(loaded.sequence + 2, started.sequence);
    try t.expect(started.offered > loaded.offered);
    try t.expectEqual(@as(usize, 0), started.pending);
    try t.expectEqual(loaded.loss.dropped_publications + 2, started.loss.dropped_publications);
    try t.expectEqual(started.offered - loaded.offered, started.loss.dropped_records - loaded.loss.dropped_records);
    try t.expect(!started.loss.counters_exhausted);

    stage = "old queued copies cannot report future loss";
    for (0..3) |i| {
        try t.expect((try host.poll()) == .frame);
        const header = host.frame.header;
        try t.expectEqual(initial.sequence + @as(u64, @intCast(i)) + 1, header.sequence);
        try t.expectEqual(@as(u32, 0), header.record_count);
        try t.expectEqual(@as(u64, 0), header.offered_records);
        try t.expectEqualDeep(o.Loss{}, header.loss);
        try view.accept(&host.frame);
    }
    try t.expect((try host.poll()) == .empty);
    try t.expect(!host.saw_debug_loss);
    try t.expect(!view.saw_debug_loss);

    stage = "actual runtime finish and lossless footer";
    try run.finish();
    live = false;
    const finished = queueFacts(host);
    try t.expect(!host.storage.usage().publisher_attached);
    while (view.footer == null) switch (try host.poll()) {
        .empty => return error.MissingCloseFooter,
        .frame => try view.accept(&host.frame),
        .closed => |footer| try view.close(footer),
    };
    const footer = view.footer.?;
    try t.expectEqual(.runtime_destroyed, footer.reason);
    try t.expectEqual(finished.sequence, footer.attempted_publications);
    try t.expectEqual(finished.offered, footer.offered_records);
    try t.expectEqualDeep(finished.loss, footer.loss);
    try t.expect(footer.loss.dropped_publications >= started.loss.dropped_publications);
    try t.expect(footer.loss.dropped_records >= started.loss.dropped_records);
    try t.expect(footer.offered_records >= started.offered);
    try t.expect(host.saw_debug_loss);
    try t.expect(view.saw_debug_loss);
    try t.expectEqual(.unavailable, view.recomputeState());
    try view.close((try host.poll()).closed);
    stage = "normal host destroy";
    try host.destroy();
    host_owner = null;
}

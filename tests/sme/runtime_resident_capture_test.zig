//! Real public owner capture/restore qualification. RuntimeOfflineBackend owns
//! all PCM; no test injects a snapshot terminal, phase prefix or install result.
const std = @import("std");
const f = @import("sme-runtime-resident-fills-fixture");
const music = f.music;
const t = std.testing;
const a = t.allocator;
fn snapshot() !*music.MusicResidentSnapshotV1 {
    return a.create(music.MusicResidentSnapshotV1);
}
fn capture(run: *f.Run, out: *music.MusicResidentSnapshotV1) !music.MusicCapturePollV1 {
    const ticket = try run.owner.captureStateV1(run.bank.?);
    try t.expectEqual(@as(u32, 1), (try run.owner.drainStatusV1()).resident_state_transactions);
    try t.expectEqual(.pending, try run.owner.pollCaptureStateV1(ticket, out));
    try run.pump();
    try f.advance(run, 256);
    try run.pump();
    const result = try run.owner.pollCaptureStateV1(ticket, out);
    try t.expect(result == .ready);
    try t.expectEqual(@as(u32, 1), (try run.owner.drainStatusV1()).resident_state_transactions);
    try run.owner.acknowledgeCaptureV1(ticket);
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).resident_state_transactions);
    try t.expectError(error.StaleResidentTransaction, run.owner.pollCaptureStateV1(ticket, out));
    return result;
}
fn restore(run: *f.Run, saved: *const music.MusicResidentSnapshotV1) !music.PhaseReceipt {
    const before = run.renderer.renderFrame();
    const ticket = try run.owner.restoreStateV1(run.bank.?, saved.slice());
    try t.expectEqual(.pending, try run.owner.pollRestoreStateV1(ticket));
    try run.pump();
    try f.advance(run, 256);
    try run.pump();
    const result = try run.owner.pollRestoreStateV1(ticket);
    if (result != .installed) std.debug.print("restore terminal: {any}\n", .{result});
    try t.expect(result == .installed);
    try t.expect(result.installed.effective_frame >= before);
    try t.expect(run.renderer.renderFrame() >= before + 256);
    var accepted: usize = 0;
    var terminals: usize = 0;
    while (try run.owner.pollReceiptV1()) |receipt| {
        if (!std.meta.eql(receipt.ticket, ticket)) continue;
        if (receipt.event == .accepted) accepted += 1 else {
            terminals += 1;
            try t.expect(receipt.event.terminal == .executed);
            try t.expectEqual(result.installed, receipt.event.terminal.executed);
        }
    }
    try t.expectEqual(@as(usize, 1), accepted);
    try t.expectEqual(@as(usize, 1), terminals);
    try t.expectEqual(@as(u32, 1), (try run.owner.drainStatusV1()).resident_state_transactions);
    try run.owner.acknowledgeRestoreV1(ticket);
    try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).resident_state_transactions);
    try t.expectError(error.StaleResidentTransaction, run.owner.pollRestoreStateV1(ticket));
    return result.installed;
}
fn start(run: *f.Run) !void {
    const pcm = try f.start(run);
    a.free(pcm);
}
fn newContext(context: u64) !*f.Run {
    const bytes = try f.build(a, .{});
    defer a.free(bytes);
    const run = try f.Run.create(.{ .context = context, .kind = .offline, .quantum_frames = 32, .control_driver = .integrated });
    errdefer run.finish() catch unreachable;
    const load = try run.owner.loadBank(bytes);
    try t.expect(try run.owner.workerOneV1());
    const status = try run.owner.pollLoad(load);
    try t.expect(status == .ready);
    run.bank = status.ready.bank;
    try run.owner.acknowledgeLoad(load);
    return run;
}
test "resident capture ready preserves silence and real restore receipt in fresh context" {
    const run = try f.create(.{}, .integrated);
    defer run.finish() catch unreachable;
    const saved = try snapshot();
    defer a.destroy(saved);
    const usage = try run.owner.memoryUsageV1();
    const ticket = try run.owner.captureStateV1(run.bank.?);
    try t.expectError(error.ResidentTransactionBusy, run.owner.captureStateV1(run.bank.?));
    const retained = try run.owner.memoryUsageV1();
    try t.expect(retained.resident_state_storage_bytes > 320 * 1024);
    try t.expect(retained.observedRetainedBytes() > usage.observedRetainedBytes());
    try run.pump();
    try f.advance(run, 256);
    try run.pump();
    try t.expect((try run.owner.pollCaptureStateV1(ticket, saved)) == .ready);
    try run.owner.acknowledgeCaptureV1(ticket);
    const fresh = try newContext(9001);
    defer fresh.finish() catch unreachable;
    _ = try restore(fresh, saved);
    try t.expectEqual(.ready, (try fresh.owner.snapshotV1()).state);
    try t.expect(fresh.owner.active_group == null);
    const pcm = try fresh.render(256);
    defer a.free(pcm);
    try t.expectEqual(@as(f32, 0), f.peak(pcm));
    const normal = try fresh.owner.start(fresh.bank.?, f.state_source);
    try t.expectEqual(@as(u64, 2), normal.request_id);
    try fresh.pump();
    try f.advance(fresh, 256);
    try fresh.pump();
    try t.expectEqual(.playing, (try fresh.owner.snapshotV1()).state);
}
test "resident capture playing restores real cursor loop and preserves independent immediate SFX" {
    for ([_]f.Driver{ .resident_split, .integrated }) |driver| {
        const run = try f.create(.{}, driver);
        defer run.finish() catch unreachable;
        try start(run);
        const sfx = try f.startSfx(run);
        try run.pump();
        try f.advance(run, 4800);
        try run.pump();
        const saved = try snapshot();
        defer a.destroy(saved);
        const captured = try capture(run, saved);
        try t.expect(captured.ready.capture_frame > f.bar_frames);
        const before_epoch = (try run.owner.snapshotV1()).transport_epoch;
        _ = try restore(run, saved);
        const status = try run.owner.snapshotV1();
        try t.expectEqual(.playing, status.state);
        try t.expect(status.transport_epoch > before_epoch);
        const actual = try run.control.musicVoiceObservation(run.owner.active_group.?);
        try t.expect(actual.loop_epoch >= 2);
        try t.expect(run.control.desired[sfx.index].active);
        const pcm = try run.render(256);
        defer a.free(pcm);
        try t.expect(f.peak(pcm) > 0.001);
    }
}
test "resident capture preserves fence prefix when collection crosses both fills and target" {
    const run = try f.create(.{}, .integrated);
    defer run.finish() catch unreachable;
    try start(run);
    _ = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try run.pump();
    const saved = try snapshot();
    defer a.destroy(saved);
    const ticket = try run.owner.captureStateV1(run.bank.?);
    try run.pump();
    try f.renderTo(run, f.start_frame + 3 * f.bar_frames + 256);
    const result = try run.owner.pollCaptureStateV1(ticket, saved);
    try t.expect(result == .ready);
    try run.pump();
    try t.expectEqual(f.state_target, (try run.owner.snapshotV1()).committed_state);
    try run.owner.acknowledgeCaptureV1(ticket);
    try f.clearReceipts(run);
    _ = try restore(run, saved);
    var status = try run.owner.snapshotV1();
    try t.expectEqual(f.state_source, status.committed_state);
    try t.expectEqual(f.segments[0], status.rendering_segment);
    try t.expect(status.pending);
    try f.advance(run, 3 * 2400);
    try run.pump();
    status = try run.owner.snapshotV1();
    try t.expectEqual(f.state_target, status.committed_state);
    try t.expect(!status.pending);
    try t.expectEqual(@as(u32, 0), run.owner.generation.?.pending_plan_leases);
}
test "resident snapshots captured inside both fills restore occurrence and target-only commit" {
    for ([_]usize{ 1, 2 }) |fill| {
        const run = try f.create(.{}, .integrated);
        defer run.finish() catch unreachable;
        try start(run);
        _ = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
        try run.pump();
        try f.renderTo(run, f.start_frame + f.bar_frames * fill + 64);
        try run.pump();
        const saved = try snapshot();
        defer a.destroy(saved);
        _ = try capture(run, saved);
        const fresh = try newContext(100 + fill);
        defer fresh.finish() catch unreachable;
        _ = try restore(fresh, saved);
        const status = try fresh.owner.snapshotV1();
        try t.expectEqual(f.state_source, status.committed_state);
        try t.expectEqual(f.segments[fill], status.rendering_segment);
        const pcm = try fresh.render(3 * 2400);
        defer a.free(pcm);
        try t.expect(f.peak(pcm) > 0.01);
        try fresh.pump();
        try t.expectEqual(f.state_target, (try fresh.owner.snapshotV1()).committed_state);
    }
}
test "resident already paused fill can restore repeatedly and resume retained choice" {
    const run = try f.create(.{}, .integrated);
    defer run.finish() catch unreachable;
    try start(run);
    _ = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try run.pump();
    try f.renderTo(run, f.start_frame + f.bar_frames + 64);
    try run.pump();
    _ = try run.owner.submitV1(run.bank.?, .pause);
    try run.pump();
    for (0..4) |_| {
        try f.advance(run, 256);
        try run.pump();
    }
    try t.expectEqual(.paused, (try run.owner.snapshotV1()).state);
    try f.clearReceipts(run);
    const saved = try snapshot();
    defer a.destroy(saved);
    _ = try capture(run, saved);
    for (0..2) |_| {
        _ = try restore(run, saved);
        try t.expectEqual(.paused, (try run.owner.snapshotV1()).state);
    }
    _ = try run.owner.submitV1(run.bank.?, .@"resume");
    try run.pump();
    try f.advance(run, 256);
    try run.pump();
    try f.advance(run, 3 * 2400);
    try run.pump();
    try t.expectEqual(f.state_target, (try run.owner.snapshotV1()).committed_state);
}
test "resident corrupt snapshot rejects before ingress and capture cancellation drains" {
    const run = try f.create(.{}, .integrated);
    defer run.finish() catch unreachable;
    try start(run);
    const saved = try snapshot();
    defer a.destroy(saved);
    _ = try capture(run, saved);
    const next = run.owner.ingress.next_ticket.load(.acquire);
    saved.bytes[17] ^= 1;
    try t.expectError(error.InvalidSnapshotChecksum, run.owner.restoreStateV1(run.bank.?, saved.slice()));
    try t.expectEqual(next, run.owner.ingress.next_ticket.load(.acquire));
    try t.expectEqual(.playing, (try run.owner.snapshotV1()).state);
    const ticket = try run.owner.captureStateV1(run.bank.?);
    try run.owner.cancelCaptureV1(ticket);
    try run.pump();
    try f.advance(run, 256);
    try run.pump();
    try t.expect((try run.owner.pollCaptureStateV1(ticket, saved)) == .failed);
    try run.owner.acknowledgeCaptureV1(ticket);
    try t.expectEqual(@as(u32, 0), run.owner.generation.?.pending_plan_leases);
}

test "resident capture pending initial entry remains distinct from never-started Ready" {
    const run = try f.create(.{}, .integrated);
    defer run.finish() catch unreachable;
    const start_ticket = try run.owner.start(run.bank.?, f.state_source);
    try run.pump();
    try t.expectEqual(.starting, (try run.owner.snapshotV1()).state);
    const saved = try snapshot();
    defer a.destroy(saved);
    const capture_ticket = try run.owner.captureStateV1(run.bank.?);
    try run.pump();
    try f.advance(run, 32);
    try run.pump();
    const captured = try run.owner.pollCaptureStateV1(capture_ticket, saved);
    try t.expect(captured == .ready);
    try t.expectEqual(@as(u64, 0), captured.ready.capture_frame);
    try run.owner.acknowledgeCaptureV1(capture_ticket);
    const fresh = try newContext(31337);
    defer fresh.finish() catch unreachable;
    const restore_ticket = try fresh.owner.restoreStateV1(fresh.bank.?, saved.slice());
    try fresh.pump();
    try f.advance(fresh, 160);
    try fresh.pump();
    try t.expect((try fresh.owner.pollRestoreStateV1(restore_ticket)) == .installed);
    try fresh.owner.acknowledgeRestoreV1(restore_ticket);
    try t.expectEqual(.starting, (try fresh.owner.snapshotV1()).state);
    try f.advance(fresh, 256);
    try fresh.pump();
    try t.expectEqual(f.state_source, (try fresh.owner.snapshotV1()).committed_state);
    try f.advance(run, 256);
    try run.pump();
    var terminal: usize = 0;
    while (try run.owner.pollReceiptV1()) |receipt| if (std.meta.eql(receipt.ticket, start_ticket) and receipt.event == .terminal) {
        terminal += 1;
        try t.expect(receipt.event.terminal == .executed);
    };
    try t.expectEqual(@as(usize, 1), terminal);
}
test "resident wrong-content and allocation failures publish nothing and leave source playing" {
    const run = try f.create(.{}, .integrated);
    defer run.finish() catch unreachable;
    try start(run);
    const saved = try snapshot();
    defer a.destroy(saved);
    _ = try capture(run, saved);
    const other = try f.create(.{ .fills = 0 }, .integrated);
    defer other.finish() catch unreachable;
    try t.expectError(error.StaleAssetGeneration, other.owner.restoreStateV1(other.bank.?, saved.slice()));
    try t.expectEqual(@as(u64, 1), other.owner.ingress.next_ticket.load(.acquire));
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    run.owner.allocator = failing.allocator();
    try t.expectError(error.OutOfMemory, run.owner.captureStateV1(run.bank.?));
    try t.expectError(error.OutOfMemory, run.owner.restoreStateV1(run.bank.?, saved.slice()));
    run.owner.allocator = a;
    try t.expectEqual(.playing, (try run.owner.snapshotV1()).state);
    try t.expectEqual(@as(u32, 0), run.owner.generation.?.pending_plan_leases);
}

test "resident checksum-valid envelope substitutions reject before groups or publication" {
    const source = try f.create(.{}, .integrated);
    defer source.finish() catch unreachable;
    try start(source);
    _ = try source.owner.submitV1(source.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try source.pump();
    const saved = try snapshot();
    defer a.destroy(saved);
    _ = try capture(source, saved);
    const decoded = try a.create(music.ResidentStateCodecV1.Decoded);
    defer a.destroy(decoded);
    const changed = try snapshot();
    defer a.destroy(changed);
    for (0..4) |mutation| {
        try music.ResidentStateCodecV1.decode(saved.slice(), decoded);
        switch (mutation) {
            0 => decoded.entries[decoded.header.entry_count - 1].segment = f.segments[0].value(),
            1 => decoded.entries[0].cue = decoded.entries[decoded.header.entry_count - 1].cue,
            2 => decoded.entries[0].occurrence = 1,
            3 => decoded.header.physical_segment = f.segments[3].value(),
            else => unreachable,
        }
        try music.ResidentStateCodecV1.encode(decoded, changed);
        const run = try newContext(400 + mutation);
        defer run.finish() catch unreachable;
        try start(run);
        const old = run.owner.active_group.?;
        const request = try run.owner.restoreStateV1(run.bank.?, changed.slice());
        try run.pump();
        try t.expect((try run.owner.pollRestoreStateV1(request)) == .failed);
        try t.expect(old.eql(run.owner.active_group.?));
        try t.expectEqual(.free, run.control.resident_transaction_slot.state.load(.acquire));
        try t.expectEqual(@as(u32, 1), run.owner.generation.?.pending_plan_leases); // retained result only
        var accepted: usize = 0;
        var terminal: usize = 0;
        while (try run.owner.pollReceiptV1()) |receipt| {
            if (!std.meta.eql(receipt.ticket, request)) continue;
            if (receipt.event == .accepted) accepted += 1 else {
                terminal += 1;
                try t.expect(receipt.event.terminal == .rejected);
            }
        }
        try t.expectEqual(@as(usize, 1), accepted);
        try t.expectEqual(@as(usize, 1), terminal);
        try run.owner.acknowledgeRestoreV1(request);
        try t.expectEqual(@as(u32, 0), run.owner.generation.?.pending_plan_leases);
        const pcm = try run.render(256);
        defer a.free(pcm);
        try t.expect(f.peak(pcm) > 0.005);
    }
}
test "resident checksum-valid overflowing loop epoch rejects before ingress or physical mutation" {
    const run = try f.create(.{}, .integrated);
    defer run.finish() catch unreachable;
    try start(run);
    const saved = try snapshot();
    defer a.destroy(saved);
    _ = try capture(run, saved);
    const decoded = try a.create(music.ResidentStateCodecV1.Decoded);
    defer a.destroy(decoded);
    try music.ResidentStateCodecV1.decode(saved.slice(), decoded);
    decoded.header.loop_epoch = std.math.maxInt(u64);
    try music.ResidentStateCodecV1.encode(decoded, saved);
    const next = run.owner.ingress.next_ticket.load(.acquire);
    const credits = run.owner.ingress.credits.load(.acquire);
    const old = run.owner.active_group.?;
    try t.expectError(error.Overflow, run.owner.restoreStateV1(run.bank.?, saved.slice()));
    try t.expectEqual(next, run.owner.ingress.next_ticket.load(.acquire));
    try t.expectEqual(credits, run.owner.ingress.credits.load(.acquire));
    try t.expect(old.eql(run.owner.active_group.?));
    try t.expectEqual(@as(u32, 0), run.owner.generation.?.pending_plan_leases);
    const pcm = try run.render(256);
    defer a.free(pcm);
    try t.expect(f.peak(pcm) > 0.005);
}
test "resident restored suffix can be paused or stopped without install-prefix confusion" {
    const source = try f.create(.{}, .integrated);
    defer source.finish() catch unreachable;
    try start(source);
    _ = try source.owner.submitV1(source.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try source.pump();
    const saved = try snapshot();
    defer a.destroy(saved);
    _ = try capture(source, saved);
    for ([_]bool{ false, true }) |pause| {
        const run = try newContext(if (pause) 601 else 600);
        defer run.finish() catch unreachable;
        _ = try restore(run, saved);
        try f.advance(run, 2400);
        try run.pump();
        const request = try run.owner.submitV1(run.bank.?, if (pause) .pause else .{ .stop = .emergency_ramp });
        try run.pump();
        for (0..5) |_| {
            try f.advance(run, 256);
            try run.pump();
        }
        var count: usize = 0;
        while (try run.owner.pollReceiptV1()) |receipt| if (std.meta.eql(receipt.ticket, request) and receipt.event == .terminal) {
            count += 1;
            try t.expect(receipt.event.terminal == .executed);
        };
        try t.expectEqual(@as(usize, 1), count);
        try t.expectEqual(@as(music.MusicRuntimeState, if (pause) .paused else .ready), (try run.owner.snapshotV1()).state);
        if (pause) {
            _ = try run.owner.submitV1(run.bank.?, .@"resume");
            try run.pump();
            for (0..3) |_| {
                try f.advance(run, 256);
                try run.pump();
            }
            try f.advance(run, 3 * 2400);
            try run.pump();
            try t.expectEqual(f.state_target, (try run.owner.snapshotV1()).committed_state);
        }
    }
}
test "resident paused second fill preserves original occurrence through restore and recapture" {
    const run = try f.create(.{}, .integrated);
    defer run.finish() catch unreachable;
    try start(run);
    _ = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try run.pump();
    try f.renderTo(run, f.start_frame + 2 * f.bar_frames + 64);
    try run.pump();
    _ = try run.owner.submitV1(run.bank.?, .pause);
    try run.pump();
    for (0..4) |_| {
        try f.advance(run, 256);
        try run.pump();
    }
    try t.expectEqual(.paused, (try run.owner.snapshotV1()).state);
    try f.clearReceipts(run);
    const saved = try snapshot();
    defer a.destroy(saved);
    const again = try snapshot();
    defer a.destroy(again);
    _ = try capture(run, saved);
    _ = try restore(run, saved);
    _ = try capture(run, again);
    const before = try a.create(music.ResidentStateCodecV1.Decoded);
    defer a.destroy(before);
    const after = try a.create(music.ResidentStateCodecV1.Decoded);
    defer a.destroy(after);
    try music.ResidentStateCodecV1.decode(saved.slice(), before);
    try music.ResidentStateCodecV1.decode(again.slice(), after);
    try t.expectEqual(@as(?u8, 1), before.header.fill_occurrence);
    try t.expectEqual(before.header.fill_occurrence, after.header.fill_occurrence);
    try t.expectEqual(before.header.physical_path_id, after.header.physical_path_id);
    try t.expectEqual(before.header.physical_fill_route, after.header.physical_fill_route);
    try t.expect(before.header.physical_path_id != 0 and before.header.physical_fill_route != null);
    try t.expectEqual(f.segments[2].value(), after.header.physical_segment);
}

test "resident replay resource seam requires exact captured bytes and rejects substitute resources" {
    const run = try f.create(.{}, .integrated);
    defer run.finish() catch unreachable;
    try start(run);
    const saved = try snapshot();
    defer a.destroy(saved);
    _ = try capture(run, saved);
    const decoded = try a.create(music.ResidentStateCodecV1.Decoded);
    defer a.destroy(decoded);
    try music.ResidentStateCodecV1.decode(saved.slice(), decoded);
    const identity: music.trace.schema.lifecycle.BankIdentity = .{ .major = 1, .minor = 0, .build_id = decoded.header.bank_build_id, .generation = run.bank.?.asset_generation, .content_hash = decoded.header.bank_content_hash };
    const Holder = struct {
        bytes: []const u8,
        fn resolve(raw: *anyopaque, _: music.trace.schema.lifecycle.SnapshotResource) ![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            return self.bytes;
        }
    };
    var holder: Holder = .{ .bytes = saved.slice() };
    var resolver: music.ResidentStateCodecV1.ResourceResolver = .{ .context = &holder, .resolve = Holder.resolve, .target = identity, .profile = decoded.header.profile, .decoded = decoded };
    const event: music.trace.schema.lifecycle.Restore = .{ .snapshot = music.ResidentStateCodecV1.resource(decoded, saved.slice()), .target_bank = identity, .migration = null, .reanchor_frontier = run.renderer.renderFrame() };
    const prepared = try resolver.prepareRestore(event);
    try resolver.validateRestore(event, prepared);
    saved.bytes[saved.length - 1] ^= 1;
    try t.expectError(error.HashMismatch, resolver.prepareRestore(event));
    try t.expect(!music.capabilities.save_restore and !music.capabilities.full_runtime);
}

test "resident capture rejection between phase receipt and block terminal retains cleanup owner" {
    const run = try f.create(.{}, .integrated);
    defer run.finish() catch unreachable;
    try start(run);
    const saved = try snapshot();
    defer a.destroy(saved);
    const ticket = try run.owner.captureStateV1(run.bank.?);
    // Race the actual observation gate before publishing it to Render. Its
    // immutable requested frame is now genuinely late, so Render rejects it.
    try f.advance(run, 32);
    try run.pump();
    const Barrier = struct {
        entered: std.atomic.Value(bool) = .init(false),
        release: std.atomic.Value(bool) = .init(false),
        fn call(raw: *anyopaque, stage: f.audio.runtime.scheduler.GateStage) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (stage != .command_receipt or self.entered.swap(true, .acq_rel)) return;
            while (!self.release.load(.acquire)) std.atomic.spinLoopHint();
        }
    };
    var barrier: Barrier = .{};
    run.control.scheduled.test_hook = .{ .context = &barrier, .call = Barrier.call };
    const Render = struct {
        run: *f.Run,
        done: std.atomic.Value(bool) = .init(false),
        fn call(self: *@This()) void {
            const pcm = self.run.render(128) catch unreachable;
            a.free(pcm);
            self.done.store(true, .release);
        }
    };
    var rendering: Render = .{ .run = run };
    const thread = try std.Thread.spawn(.{}, Render.call, .{&rendering});
    var joined = false;
    defer if (!joined) {
        barrier.release.store(true, .release);
        thread.join();
        run.control.scheduled.test_hook = null;
    };
    while (!barrier.entered.load(.acquire) and !rendering.done.load(.acquire)) std.atomic.spinLoopHint();
    try t.expect(barrier.entered.load(.acquire));
    try t.expectEqual(.pending, try run.owner.pollCaptureStateV1(ticket, saved));
    try t.expectError(error.DrainPending, run.owner.acknowledgeCaptureV1(ticket));
    try t.expect(run.control.resident_transaction_slot.state.load(.acquire) != .free);
    barrier.release.store(true, .release);
    thread.join();
    joined = true;
    run.control.scheduled.test_hook = null;
    try run.pump();
    try t.expect((try run.owner.pollCaptureStateV1(ticket, saved)) == .failed);
    try run.owner.acknowledgeCaptureV1(ticket);
    try t.expectEqual(.free, run.control.resident_transaction_slot.state.load(.acquire));
    try t.expectEqual(@as(u32, 0), run.owner.generation.?.pending_plan_leases);
}
test "resident late staging allocation failure retains old music and returns all preparation credits" {
    const source = try f.create(.{}, .integrated);
    defer source.finish() catch unreachable;
    try start(source);
    _ = try source.owner.submitV1(source.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try source.pump();
    const saved = try snapshot();
    defer a.destroy(saved);
    _ = try capture(source, saved);
    const run = try newContext(888);
    defer run.finish() catch unreachable;
    try start(run);
    const old = run.owner.active_group.?;
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 1 });
    run.owner.allocator = failing.allocator();
    const request = try run.owner.restoreStateV1(run.bank.?, saved.slice());
    try run.pump();
    run.owner.allocator = a;
    const result = try run.owner.pollRestoreStateV1(request);
    try t.expect(result == .failed);
    try t.expectEqual(.out_of_memory, result.failed);
    try t.expect(old.eql(run.owner.active_group.?));
    try t.expectEqual(.free, run.control.resident_transaction_slot.state.load(.acquire));
    try run.owner.acknowledgeRestoreV1(request);
    try run.pump();
    try t.expectEqual(@as(u32, 0), run.owner.generation.?.pending_plan_leases);
    const pcm = try run.render(256);
    defer a.free(pcm);
    try t.expect(f.peak(pcm) > 0.005);
}
test "resident shutdown before and after capture or restore gates drains retained owners" {
    for ([_]bool{ false, true }) |executed| {
        const run = try f.create(.{}, .integrated);
        defer run.finish() catch unreachable;
        try start(run);
        const saved = try snapshot();
        defer a.destroy(saved);
        const ticket = try run.owner.captureStateV1(run.bank.?);
        try run.pump();
        if (executed) try f.advance(run, 32);
        try run.owner.shutdown();
        try run.pump();
        try f.advance(run, 256);
        try run.pump();
        const result = try run.owner.pollCaptureStateV1(ticket, saved);
        try t.expect(result != .pending);
        try t.expectEqual(executed, result == .ready);
        try run.owner.acknowledgeCaptureV1(ticket);
    }
    const source = try f.create(.{}, .integrated);
    defer source.finish() catch unreachable;
    try start(source);
    const saved = try snapshot();
    defer a.destroy(saved);
    _ = try capture(source, saved);
    for ([_]bool{ false, true }) |executed| {
        const run = try newContext(if (executed) 890 else 891);
        defer run.finish() catch unreachable;
        const ticket = try run.owner.restoreStateV1(run.bank.?, saved.slice());
        try run.pump();
        if (executed) try f.advance(run, 256);
        try run.owner.shutdown();
        try run.pump();
        try f.advance(run, 256);
        try run.pump();
        const result = try run.owner.pollRestoreStateV1(ticket);
        try t.expect(result != .pending);
        try t.expectEqual(executed, result == .installed);
        var terminals: usize = 0;
        while (try run.owner.pollReceiptV1()) |receipt| if (std.meta.eql(receipt.ticket, ticket) and receipt.event == .terminal) {
            terminals += 1;
        };
        try t.expectEqual(@as(usize, 1), terminals);
        try run.owner.acknowledgeRestoreV1(ticket);
    }
}

test "resident repeated same-segment fills retain occurrence identity through capture restore" {
    const run = try @import("sme-runtime-resident-capture-fixture").repeated();
    defer run.finish() catch unreachable;
    try start(run);
    _ = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try run.pump();
    try f.renderTo(run, f.start_frame + 2 * f.bar_frames + 64);
    try run.pump();
    try t.expectEqual(f.segments[1], (try run.owner.snapshotV1()).rendering_segment);
    const saved = try snapshot();
    defer a.destroy(saved);
    _ = try capture(run, saved);
    const decoded = try a.create(music.ResidentStateCodecV1.Decoded);
    defer a.destroy(decoded);
    try music.ResidentStateCodecV1.decode(saved.slice(), decoded);
    try t.expectEqual(@as(?u8, 1), decoded.header.fill_occurrence);
    try t.expectEqual(@as(u8, 1), decoded.header.entry_count);
    try t.expectEqual(@as(u8, 2), decoded.entries[0].occurrence);
    _ = try restore(run, saved);
    const again = try snapshot();
    defer a.destroy(again);
    _ = try capture(run, again);
    try music.ResidentStateCodecV1.decode(again.slice(), decoded);
    try t.expectEqual(@as(?u8, 1), decoded.header.fill_occurrence);
    try f.advance(run, 2400);
    try run.pump();
    try t.expectEqual(f.state_target, (try run.owner.snapshotV1()).committed_state);
}

test "resident atomic restore preserves a real old target terminal executed after staging" {
    const run = try f.create(.{}, .integrated);
    defer run.finish() catch unreachable;
    try start(run);
    const saved = try snapshot();
    defer a.destroy(saved);
    _ = try capture(run, saved);
    const old = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try run.pump();
    const target_frame = f.start_frame + 3 * f.bar_frames;
    try f.renderTo(run, target_frame - 32);
    try run.pump();
    const restored = try run.owner.restoreStateV1(run.bank.?, saved.slice());
    try run.pump();
    // Old target executes before the later atomic install, with no intervening
    // Control collection. Its public terminal must stay executed, never cancel.
    try f.advance(run, 256);
    try run.pump();
    const result = try run.owner.pollRestoreStateV1(restored);
    try t.expect(result == .installed);
    try t.expect(result.installed.effective_frame > target_frame);
    var old_terminals: usize = 0;
    var new_terminals: usize = 0;
    while (try run.owner.pollReceiptV1()) |receipt| if (receipt.event == .terminal) {
        if (std.meta.eql(receipt.ticket, old)) {
            old_terminals += 1;
            try t.expect(receipt.event.terminal == .executed);
            try t.expectEqual(target_frame, receipt.event.terminal.executed.effective_frame);
        }
        if (std.meta.eql(receipt.ticket, restored)) {
            new_terminals += 1;
            try t.expect(receipt.event.terminal == .executed);
        }
    };
    try t.expectEqual(@as(usize, 1), old_terminals);
    try t.expectEqual(@as(usize, 1), new_terminals);
    try t.expectEqual(f.state_source, (try run.owner.snapshotV1()).committed_state);
    try run.owner.acknowledgeRestoreV1(restored);
}
test "resident target-frame capture uses actual execution order and commits saved target once" {
    const run = try f.create(.{}, .integrated);
    defer run.finish() catch unreachable;
    try start(run);
    _ = try run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try run.pump();
    const target_frame = f.start_frame + 3 * f.bar_frames;
    try f.renderTo(run, target_frame);
    const saved = try snapshot();
    defer a.destroy(saved);
    const ticket = try run.owner.captureStateV1(run.bank.?);
    try run.pump();
    try f.advance(run, 32);
    const result = try run.owner.pollCaptureStateV1(ticket, saved);
    try t.expect(result == .ready);
    try t.expectEqual(target_frame, result.ready.capture_frame);
    try run.owner.acknowledgeCaptureV1(ticket);
    try run.pump();
    try f.clearReceipts(run);
    const decoded = try a.create(music.ResidentStateCodecV1.Decoded);
    defer a.destroy(decoded);
    try music.ResidentStateCodecV1.decode(saved.slice(), decoded);
    try t.expectEqual(@as(u8, 3), decoded.header.executed_prefix);
    try t.expectEqual(@as(u8, 0), decoded.header.entry_count);
    try t.expectEqual(f.segments[3].value(), decoded.header.physical_segment);
    const selector_index = for (run.owner.generation.?.loaded.tables.states) |state| {
        if (state.key.id == f.state_target.value()) break state.selector;
    } else unreachable;
    const before_revision = run.owner.generation.?.director.?.selectors[selector_index].revision;
    _ = try restore(run, saved);
    try t.expectEqual(f.state_target, (try run.owner.snapshotV1()).committed_state);
    try t.expectEqual(before_revision, run.owner.generation.?.director.?.selectors[selector_index].revision);
}
test "resident restore owns copied input and queue pressure leaves no transaction claim" {
    const run = try f.create(.{}, .integrated);
    defer run.finish() catch unreachable;
    try start(run);
    const saved = try snapshot();
    defer a.destroy(saved);
    _ = try capture(run, saved);
    const request = try run.owner.restoreStateV1(run.bank.?, saved.slice());
    @memset(saved.bytes[0..saved.length], 0);
    try run.pump();
    try f.advance(run, 256);
    try run.pump();
    try t.expect((try run.owner.pollRestoreStateV1(request)) == .installed);
    try run.owner.acknowledgeRestoreV1(request);
    _ = try capture(run, saved);
    try f.clearReceipts(run);
    var submitted: usize = 0;
    while (true) {
        _ = run.owner.submitV1(run.bank.?, .{ .set_state = .{ .state = f.state_source } }) catch |err| {
            try t.expectEqual(error.CommandQueueFull, err);
            break;
        };
        submitted += 1;
    }
    try t.expect(submitted > 0);
    const next = run.owner.ingress.next_ticket.load(.acquire);
    try t.expectError(error.CommandQueueFull, run.owner.restoreStateV1(run.bank.?, saved.slice()));
    try t.expectEqual(next, run.owner.ingress.next_ticket.load(.acquire));
    try t.expectEqual(@as(u32, 0), run.owner.generation.?.pending_plan_leases);
}

test "resident nonzero loop intro cannot be restored as a later physical epoch" {
    const run = try @import("sme-runtime-resident-capture-fixture").nonzeroLoop();
    defer run.finish() catch unreachable;
    try start(run);
    try f.advance(run, 4800);
    try run.pump();
    const saved = try snapshot();
    defer a.destroy(saved);
    _ = try capture(run, saved);
    const decoded = try a.create(music.ResidentStateCodecV1.Decoded);
    defer a.destroy(decoded);
    try music.ResidentStateCodecV1.decode(saved.slice(), decoded);
    try t.expect(decoded.header.loop_epoch > 0);
    try t.expect(decoded.header.cursor >= 1200 and decoded.header.cursor < 2400);
    const changed = try snapshot();
    defer a.destroy(changed);
    decoded.header.cursor = 0;
    try music.ResidentStateCodecV1.encode(decoded, changed);
    const next = run.owner.ingress.next_ticket.load(.acquire);
    const credits = run.owner.ingress.credits.load(.acquire);
    const old = run.owner.active_group.?;
    try t.expectError(error.InvalidSnapshot, run.owner.restoreStateV1(run.bank.?, changed.slice()));
    try t.expectEqual(next, run.owner.ingress.next_ticket.load(.acquire));
    try t.expectEqual(credits, run.owner.ingress.credits.load(.acquire));
    try t.expect(old.eql(run.owner.active_group.?));
    try t.expectEqual(@as(u32, 0), run.owner.generation.?.pending_plan_leases);
    // The real captured nonzero-start coordinate remains importable and loops.
    _ = try restore(run, saved);
    const observation = try run.control.musicVoiceObservation(run.owner.active_group.?);
    try t.expect(observation.cursor >= 1200 and observation.cursor < 2400);
    try t.expect(observation.loop_epoch > 0);
    const pcm = try run.render(256);
    defer a.free(pcm);
    try t.expect(f.peak(pcm) > 0.005);
}

fn replaceSavedLogicalBar(logical: *music.director.DirectorResidentSnapshotV1, bar: u64) !void {
    // Decode the declared canonical prefix, rather than using native layout.
    var decoder: music.trace.codec.Decoder = .{ .bytes = logical.payload[0..logical.length] };
    _ = try decoder.get(u64); // magic
    _ = try decoder.get(u16); // version
    _ = try decoder.get(u16); // selector algorithm
    _ = try decoder.get(u64); // build
    _ = try decoder.get(u64); // seed
    _ = try decoder.get(music.director.ResidentPlaybackMode);
    _ = try decoder.get(u64); // state
    _ = try decoder.get(u64); // segment
    _ = try decoder.get(u64); // entered bar
    var encoder: music.trace.codec.Encoder = .{ .bytes = logical.payload[decoder.offset..][0..8] };
    try encoder.put(bar);
}

test "resident logical bar corruption and exhausted finite suffix reject before publication" {
    const source = try f.create(.{}, .integrated);
    defer source.finish() catch unreachable;
    try start(source);
    _ = try source.owner.submitV1(source.bank.?, .{ .set_state = .{ .state = f.state_target } });
    try source.pump();
    const saved = try snapshot();
    defer a.destroy(saved);
    _ = try capture(source, saved);
    const decoded = try a.create(music.ResidentStateCodecV1.Decoded);
    defer a.destroy(decoded);
    const changed = try snapshot();
    defer a.destroy(changed);
    for (0..3) |mutation| {
        try music.ResidentStateCodecV1.decode(saved.slice(), decoded);
        try t.expectEqual(@as(u8, 3), decoded.header.entry_count);
        decoded.header.logical_bar = std.math.maxInt(u64) - @as(u64, @intFromBool(mutation != 0));
        if (mutation == 2) try replaceSavedLogicalBar(&decoded.logical, decoded.header.logical_bar);
        try music.ResidentStateCodecV1.encode(decoded, changed);
        const run = try newContext(2200 + mutation);
        defer run.finish() catch unreachable;
        try start(run);
        const old = run.owner.active_group.?;
        const epoch = run.owner.generation.?.transport.transport_epoch;
        const request = try run.owner.restoreStateV1(run.bank.?, changed.slice());
        try run.pump();
        const result = try run.owner.pollRestoreStateV1(request);
        try t.expect(result == .failed);
        if (mutation == 2) {
            try t.expectEqual(decoded.header.logical_bar, run.owner.resident_state.?.staging.result.saved_bar);
            try t.expectEqual(.resource_limit, result.failed);
        }
        try t.expect(old.eql(run.owner.active_group.?));
        try t.expectEqual(epoch, run.owner.generation.?.transport.transport_epoch);
        try t.expectEqual(.free, run.control.resident_transaction_slot.state.load(.acquire));
        var accepted: usize = 0;
        var terminal: usize = 0;
        while (try run.owner.pollReceiptV1()) |receipt| {
            if (!std.meta.eql(receipt.ticket, request)) continue;
            if (receipt.event == .accepted) accepted += 1 else {
                terminal += 1;
                try t.expect(receipt.event.terminal == .rejected);
            }
        }
        try t.expectEqual(@as(usize, 1), accepted);
        try t.expectEqual(@as(usize, 1), terminal);
        try run.owner.acknowledgeRestoreV1(request);
        try t.expectEqual(@as(u32, 0), run.owner.generation.?.pending_plan_leases);
        try t.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).resident_state_transactions);
        const pcm = try run.render(256);
        defer a.free(pcm);
        try t.expect(f.peak(pcm) > 0.005);
    }
}

const std = @import("std");
const f = @import("sme-runtime-v1-fixture");
const audio = @import("bugu_audio");
const music = audio.music;
const a = std.testing.allocator;

test "R14-A public uninitialized owner validates version capacity context before binding" {
    const control = try audio.ControlRuntime.create(a);
    defer a.destroy(control);
    const renderer = try a.create(audio.RuntimeRenderer);
    defer a.destroy(renderer);
    renderer.* = audio.RuntimeRenderer.init(control, 48000);
    try std.testing.expectError(error.UnsupportedVersion, music.MusicRuntime.createV1(a, control, renderer, .{ .version = 2 }));
    try std.testing.expectError(error.UnsupportedCapacity, music.MusicRuntime.createV1(a, control, renderer, .{ .capacity = .{ .request_slots = 32 } }));
    try std.testing.expectError(error.InvalidState, music.MusicRuntime.createV1(a, control, renderer, .{ .context = 0 }));
    try std.testing.expect(control.music_runtime == null and renderer.music_trace == null);
    try control.destroy();
}

test "R14-A same owner rejects duplicate binding and legacy ingress mode" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    const snapshot = try run.owner.snapshotV1();
    try std.testing.expectEqual(.uninitialized, snapshot.state);
    try std.testing.expect(snapshot.bank == null);
    try std.testing.expect(!snapshot.committed_state.isValid());
    try std.testing.expectEqual(@as(u64, 0), run.owner.bankGeneration().value());
    try std.testing.expectEqual([_]u8{0} ** 32, run.owner.bankHash());
    try std.testing.expect(!run.owner.recordingHeader().complete);
    try std.testing.expectEqual(@as(usize, 0), run.owner.scheduleRecords().len);
    try std.testing.expectEqual(@as(usize, 0), run.owner.replayInputs().len);
    try std.testing.expectError(error.InvalidState, music.MusicRuntime.createV1(a, run.control, run.renderer, .{}));
    try std.testing.expectError(error.InvalidMode, run.owner.update());
    try std.testing.expectError(error.InvalidMode, run.owner.submit(@enumFromInt(1), .{ .request_id = 1, .payload = .pause }));
    try std.testing.expect(!music.capabilities.full_runtime and !music.capabilities.streaming_runtime and !music.capabilities.fill_runtime);
}

test "R14-A actual foreign Control thread rejects load poll start pump drain and shutdown" {
    const run = try f.Run.create(.{ .context = 71 });
    defer run.finish() catch unreachable;
    try run.load();
    const Worker = struct {
        run: *f.Run,
        result: ?anyerror = null,
        fn call(self: *@This()) void {
            self.check() catch |err| {
                self.result = err;
            };
        }
        fn check(self: *@This()) !void {
            try std.testing.expectError(error.WrongThread, self.run.owner.loadBank("invalid"));
            try std.testing.expectError(error.WrongThread, self.run.owner.pollLoad(.{ .context = 71, .sequence = 1 }));
            try std.testing.expectError(error.WrongThread, self.run.owner.start(self.run.bank.?, f.source.state_calm));
            try std.testing.expectError(error.WrongThread, self.run.owner.pumpResidentV1(1));
            try std.testing.expectError(error.WrongThread, self.run.owner.drainStatusV1());
            try std.testing.expectError(error.WrongThread, self.run.owner.shutdown());
            try std.testing.expectError(error.WrongThread, self.run.owner.destroyQuiescent());
        }
    };
    var worker: Worker = .{ .run = run };
    const thread = try std.Thread.spawn(.{}, Worker.call, .{&worker});
    thread.join();
    try std.testing.expect(worker.result == null);
    try std.testing.expectEqual(.ready, (try run.owner.snapshotV1()).state);
}

test "R14-A wrong context and full-generation stale handles fail without ticket or receipt mutation" {
    const run = try f.Run.create(.{ .context = 42 });
    defer run.finish() catch unreachable;
    try run.load();
    var wrong = run.bank.?;
    wrong.context += 1;
    try std.testing.expectError(error.WrongContext, run.owner.submitV1(wrong, .pause));
    wrong = run.bank.?;
    wrong.asset_generation += @as(u64, 1) << 32;
    try std.testing.expectError(error.StaleAssetGeneration, run.owner.submitV1(wrong, .pause));
    wrong = run.bank.?;
    wrong.handle.generation += 1;
    try std.testing.expectError(error.StaleAssetGeneration, run.owner.start(wrong, f.source.state_calm));
    try std.testing.expectError(error.UnsupportedOperation, run.owner.submitV1(run.bank.?, .{ .seek_preview = .{ .segment = @enumFromInt(1), .frame = 0 } }));
    try std.testing.expect((try run.owner.pollReceiptV1()) == null);
    const request = try run.owner.submitV1(run.bank.?, .pause);
    try std.testing.expectEqual(@as(u64, 1), request.request_id);
}

test "R14-A MPSC ticket ordering survives a producer stalled before and after numbering" {
    for ([_]music.MusicRuntime.IngressStage{ .claimed, .numbered }) |stage| {
        const run = try f.Run.create(.{});
        defer run.finish() catch unreachable;
        try run.load();
        const Barrier = struct {
            stage: music.MusicRuntime.IngressStage,
            entered: std.atomic.Value(bool) = .init(false),
            resume_thread: std.atomic.Value(bool) = .init(false),
            fn call(raw: *anyopaque, at: music.MusicRuntime.IngressStage, payload: music.MusicRequestPayload) void {
                const self: *@This() = @ptrCast(@alignCast(raw));
                if (at != self.stage or payload != .pause) return;
                self.entered.store(true, .release);
                while (!self.resume_thread.load(.acquire)) std.atomic.spinLoopHint();
            }
        };
        var barrier: Barrier = .{ .stage = stage };
        run.owner.ingress.test_hook = .{ .context = &barrier, .call = Barrier.call };
        const Producer = struct {
            run: *f.Run,
            ticket: ?music.MusicRequestTicketV1 = null,
            fn call(self: *@This()) void {
                self.ticket = self.run.owner.submitV1(self.run.bank.?, .pause) catch unreachable;
            }
        };
        var producer: Producer = .{ .run = run };
        const thread = try std.Thread.spawn(.{}, Producer.call, .{&producer});
        var joined = false;
        defer if (!joined) {
            barrier.resume_thread.store(true, .release);
            thread.join();
        };
        while (!barrier.entered.load(.acquire)) std.atomic.spinLoopHint();
        const second = try run.owner.submitV1(run.bank.?, .@"resume");
        try run.pump();
        if (stage == .numbered) {
            try std.testing.expectEqual(@as(u64, 2), second.request_id);
            try std.testing.expect((try run.owner.pollReceiptV1()) == null);
        } else {
            try std.testing.expectEqual(@as(u64, 1), second.request_id);
            const accepted = (try run.owner.pollReceiptV1()).?;
            const terminal = (try run.owner.pollReceiptV1()).?;
            try std.testing.expectEqual(second, accepted.ticket);
            try std.testing.expect(accepted.event == .accepted and terminal.event == .terminal);
        }
        barrier.resume_thread.store(true, .release);
        thread.join();
        joined = true;
        run.owner.ingress.test_hook = null;
        try run.pump();
        try run.pump();
        const accepted = (try run.owner.pollReceiptV1()).?;
        const terminal = (try run.owner.pollReceiptV1()).?;
        try std.testing.expectEqual(producer.ticket.?, accepted.ticket);
        try std.testing.expectEqual(accepted.ticket, terminal.ticket);
        if (stage == .numbered) {
            try std.testing.expectEqual(second, (try run.owner.pollReceiptV1()).?.ticket);
            try std.testing.expectEqual(second, (try run.owner.pollReceiptV1()).?.ticket);
        }
        try std.testing.expect((try run.owner.pollReceiptV1()) == null);
    }
}

test "R14-A ordinary saturation preserves reserved pause admission and all shutdown receipts" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    for (0..3968) |_| _ = try run.owner.submitV1(run.bank.?, .@"resume");
    try std.testing.expectError(error.CommandQueueFull, run.owner.submitV1(run.bank.?, .@"resume"));
    for (0..128) |_| _ = try run.owner.submitV1(run.bank.?, .pause);
    try std.testing.expectError(error.CommandQueueFull, run.owner.submitV1(run.bank.?, .pause));
    try run.owner.shutdown();
    for (0..8) |_| try run.pump();
    var previous: u64 = 0;
    var count: usize = 0;
    while (try run.owner.pollReceiptV1()) |receipt| {
        if (receipt.event == .accepted) {
            try std.testing.expectEqual(previous + 1, receipt.ticket.request_id);
            previous = receipt.ticket.request_id;
        } else try std.testing.expectEqual(previous, receipt.ticket.request_id);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 8192), count);
    try std.testing.expectEqual(@as(u32, 0), (try run.owner.drainStatusV1()).queued_requests);
}

test "R14-A unpolled receipt credits bound admission and polling returns credits" {
    const run = try f.Run.create(.{});
    defer run.finish() catch unreachable;
    try run.load();
    // No active music is necessary: each accepted resume has one real rejected
    // Control outcome, consuming its two reserved records without renderer work.
    for (0..8064) |_| {
        _ = try run.owner.submitV1(run.bank.?, .@"resume");
        try run.pump();
    }
    try std.testing.expectError(error.CommandQueueFull, run.owner.submitV1(run.bank.?, .@"resume"));
    _ = (try run.owner.pollReceiptV1()).?;
    _ = (try run.owner.pollReceiptV1()).?;
    _ = try run.owner.submitV1(run.bank.?, .@"resume");
    try run.pump();
    // Reserved commands still own a distinct receipt-credit floor.
    _ = try run.owner.submitV1(run.bank.?, .pause);
}

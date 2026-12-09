//! Seek-only lower gate: real file-backed Opus, accepted Worker completions,
//! and the production renderer. This is not public four-stem qualification.
const std = @import("std");
const rt = @import("bugu_audio").runtime;
const tx = rt.resident_transaction;
const ch = @import("sme-channels");
const streaming = @import("sme-streaming");
const indexer = @import("sme-stream-index");
const fixtures = @import("sme-opus-fixtures");
const t = std.testing;
const a = t.allocator;

fn singleton(handle: rt.GroupHandle) tx.GroupSet {
    var result: tx.GroupSet = .{ .count = 1 };
    result.items[0] = handle;
    return result;
}

test "preview seek guard preserves absent descriptor hashes and seals every field" {
    try rt.stream_reload_testing.expectHistoricalHashesUnchanged();
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    defer control.destroy() catch @panic("hash runtime cleanup failed");
    var slot: tx.Slot = .{ .desc = .{ .restore = .{ .profile = .stream_direct_v1, .bank_generation = 7, .expected_transport_epoch = 3, .new_transport_epoch = 4, .install_frame = 128 } } };
    const legacy = rt.preview_seek_testing.descriptorHash(control, &slot);
    try t.expectEqualStrings("4afa7aa99014ef004e88712a44a884d273deb52dca4da69ff6737a39ce410a46", &std.fmt.bytesToHex(legacy, .lower));
    const guard: tx.PreviewSeekGuard = .{ .outgoing = .{ .index = 0, .generation = 1 }, .segment = 11, .source_incarnation = 1, .mutation_epoch = 1 };
    slot.desc.restore.seek_guard = guard;
    const sealed = rt.preview_seek_testing.descriptorHash(control, &slot);
    try t.expect(!std.mem.eql(u8, &legacy, &sealed));
    for (0..5) |field| {
        slot.desc.restore.seek_guard = guard;
        const changed = &slot.desc.restore.seek_guard.?;
        switch (field) {
            0 => changed.outgoing.index += 1,
            1 => changed.outgoing.generation += 1,
            2 => changed.segment += 1,
            3 => changed.source_incarnation += 1,
            4 => changed.mutation_epoch += 1,
            else => unreachable,
        }
        try t.expect(!std.mem.eql(u8, &sealed, &rt.preview_seek_testing.descriptorHash(control, &slot)));
    }
    slot.desc.restore.seek_guard = null;
    try t.expectEqual(legacy, rt.preview_seek_testing.descriptorHash(control, &slot));
}

test "preview seek guard never grants Ready Paused cross-generation or other-profile admission" {
    const control = try rt.ControlRuntime.create(a);
    defer a.destroy(control);
    defer control.destroy() catch @panic("admission runtime cleanup failed");
    const outgoing: rt.GroupHandle = .{ .index = 0, .generation = 1 };
    const valid: tx.RestoreDesc = .{ .profile = .stream_direct_v1, .bank_generation = 7, .expected_transport_epoch = 3, .new_transport_epoch = 4, .install_frame = 128, .old_groups = singleton(outgoing), .replacement = .{ .index = 1, .generation = 1 }, .seek_guard = .{ .outgoing = outgoing, .segment = 11, .source_incarnation = 1, .mutation_epoch = 1 } };
    for (0..12) |case| {
        var desc = valid;
        switch (case) {
            0 => desc.profile = .resident_v1,
            1 => desc.profile = .stream_fill_v1,
            2 => desc.profile = .stream_reload_v1,
            3 => desc.expected_bank_generation = 8,
            4 => desc.old_groups.count = 0,
            5 => desc.old_groups.count = 2,
            6 => desc.old_groups.items[0].generation += 1,
            7 => desc.paused = true,
            8 => desc.old_plan = .{ .index = 0, .generation = 1 },
            9 => desc.replacement = null,
            10 => desc.seek_guard.?.source_incarnation = 2,
            11 => desc.seek_guard.?.mutation_epoch = 0,
            else => unreachable,
        }
        try t.expectError(error.UnsupportedOperation, control.prepareResidentRestore(desc));
        try t.expectEqual(tx.State.free, control.resident_transaction_slot.state.load(.acquire));
    }
}

const Rig = struct {
    const origin: u64 = 17017;
    temporary: std.testing.TmpDir,
    file_source: streaming.FileSource,
    index: indexer.Index,
    service: *streaming.Service,
    asset: streaming.Asset,
    control: *rt.ControlRuntime,
    renderer: *rt.RuntimeRenderer,
    token: rt.SampleOwner,
    handles: [2]?streaming.Handle = @splat(null),
    old: ?rt.GroupHandle = null,
    fresh: ?rt.GroupHandle = null,

    fn create() !*Rig {
        const self = try a.create(Rig);
        errdefer a.destroy(self);
        self.* = .{ .temporary = std.testing.tmpDir(.{}), .file_source = undefined, .index = undefined, .service = undefined, .asset = undefined, .control = undefined, .renderer = undefined, .token = rt.SampleOwner.initStreamToken() };
        errdefer self.temporary.cleanup();
        const fixture = fixtures.cases[0];
        try self.temporary.dir.writeFile(std.testing.io, .{ .sub_path = "seek.opus", .data = fixture.encoded });
        const file = try self.temporary.dir.openFile(std.testing.io, "seek.opus", .{});
        errdefer file.close(std.testing.io);
        self.file_source = .{ .file = file, .io = std.testing.io, .length = fixture.encoded.len };
        self.index = try indexer.build(a, fixture.encoded, .{ .interval_frames = 4800, .target_chunk_bytes = 8192 });
        errdefer self.index.deinit();
        self.service = try streaming.Service.create(a, .{ .max_streams = 4, .job_capacity = 4, .completion_capacity = 4, .ring_frames = 1024, .decode_chunk_frames = 128, .critical_frames = 64, .low_frames = 256, .high_frames = 768, .max_encoded_chunk_bytes = 65536 });
        errdefer self.service.destroy() catch {};
        const idx = &self.index;
        self.asset = try self.service.prepareAsset(.{ .sound_index = 0, .sound = .{ .key = .{ .id = 11 }, .storage = .streaming, .layout = idx.info.layout, .channels = idx.info.channels, .channel_mask = idx.info.channel_mask, .frames = idx.info.audible_frames, .blob_length = fixture.encoded.len, .audio_hash = idx.encoded_hash, .chunks = .{ .count = @intCast(idx.chunks.len) }, .seeks = .{ .count = @intCast(idx.seeks.len) } }, .codec = idx.info.codec(@splat(1)), .chunks = idx.chunks, .seeks = idx.seeks, .source = self.file_source.source() });
        self.control = try rt.ControlRuntime.create(a);
        self.renderer = try a.create(rt.RuntimeRenderer);
        try self.control.attachStreaming(self.service, null);
        self.renderer.* = try rt.RuntimeRenderer.initWithLayout(self.control, 48000, ch.mono);
        return self;
    }
    fn tick(self: *Rig) !void {
        _ = try self.control.controlTick(rt.max_control_drain);
    }
    fn render(self: *Rig, pcm: []f32) void {
        self.renderer.render(pcm, @intCast(pcm.len), 1);
    }
    fn to(self: *Rig, frame: u64) void {
        var pcm: [64]f32 = undefined;
        while (self.renderer.renderFrame() < frame) self.render(pcm[0..@min(pcm.len, frame - self.renderer.renderFrame())]);
    }
    fn group(self: *Rig, ordinal: usize, start_cursor: u64) !rt.GroupHandle {
        const epoch: u64 = ordinal + 1;
        const handle = try self.service.open(&self.asset, .{ .generation = 1, .transport_epoch = epoch, .group = epoch, .layer = 31, .start_cursor = origin + start_cursor, .loop = .{ .start = origin + 32, .end = origin + 192 }, .deadline_frame = 128 });
        self.handles[ordinal] = handle;
        const source = try self.service.renderSource(handle);
        return self.control.prepareMusicGroup(.{ .segment = 11, .generation = 1, .layout = ch.mono, .segment_frames = 256, .start_cursor = start_cursor, .loop = .{ .start = 32, .end = 192 }, .layers = &.{.{ .owner = &self.token, .layout = ch.mono, .generation = 1, .asset_frame_origin = origin, .stream = source, .authored = .{ .layer_id = 31 } }} }, ch.mono, 48000);
    }
    fn fill(self: *Rig, ordinal: usize) !void {
        // Exactly four real chunks; no replenishment after install publication.
        for (0..4) |_| {
            try t.expect((try self.service.request(self.handles[ordinal].?)) != null);
            try t.expect((try self.service.workerOne()) != null);
            try self.tick();
        }
    }
    fn submit(self: *Rig, plan: u64, at: u64, epoch: u64, payload: rt.ScheduledPayload) !rt.scheduler.Handle {
        const command: rt.ScheduledCommand = .{ .identity = .{ .command_id = plan, .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(epoch), .plan_id = @enumFromInt(plan), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(1), .asset_generation = @enumFromInt(1) }, .phase_order = 0, .execute_frame = at, .group_id = plan }, .payload = payload };
        const block = try self.control.prepareSchedule(at, at + 1, &.{command});
        try self.control.submitSchedule(block);
        try self.tick();
        return block;
    }
    fn start(self: *Rig, target: u64, visible: bool) !void {
        self.old = try self.group(0, 40);
        try self.fill(0);
        const started = try self.submit(1, 128, 1, .{ .group_start = .{ .group = self.old.? } });
        self.to(192);
        try t.expectEqual(.success, (try self.control.scheduleResult(started)).?.receipts[0].result);
        try self.control.releaseSchedule(started);
        self.fresh = try self.group(1, target);
        try self.fill(1);
        if (visible) self.to(193);
    }
    fn descriptor(self: *Rig, at: u64) !tx.RestoreDesc {
        const observed = try self.control.musicVoiceObservation(self.old.?);
        return .{ .profile = .stream_direct_v1, .bank_generation = 1, .expected_transport_epoch = 1, .new_transport_epoch = 2, .install_frame = at, .old_groups = singleton(self.old.?), .replacement = self.fresh, .seek_guard = .{ .outgoing = self.old.?, .segment = 11, .source_incarnation = observed.source_incarnation, .mutation_epoch = observed.mutation_epoch } };
    }
    fn close(self: *Rig) !void {
        try self.control.submitShutdown();
        try self.tick();
        self.to(self.renderer.renderFrame() + 128);
        try self.tick();
        try self.control.destroy();
        for (self.handles) |maybe| if (maybe) |handle| try self.service.close(handle);
        self.asset.retire();
        try t.expect(self.asset.canDestroy());
        try self.service.destroy();
        self.token.retire();
        try t.expect(self.token.canDestroy());
        self.index.deinit();
        self.file_source.file.close(std.testing.io);
        self.temporary.cleanup();
        a.destroy(self.renderer);
        a.destroy(self.control);
        a.destroy(self);
    }
};

fn oracle(frame: usize) f32 {
    return @bitCast(std.mem.readInt(u32, fixtures.cases[0].oracle[frame * 4 ..][0..4], .little));
}

test "preview seek real lower install preserves old audio then installs exact non-grid and intro frame zero" {
    for ([_]u64{ 37, 0 }) |target| {
        const rig = try Rig.create();
        defer rig.close() catch @panic("seek success cleanup failed");
        try rig.start(target, true);
        const ticket = try rig.control.prepareResidentRestore(try rig.descriptor(384));
        _ = try rig.submit(2, 384, 2, .{ .resident_restore = .{ .transaction = ticket } });
        rig.to(383);
        const old_cursor = rig.renderer.musicGroup(rig.old.?).?.cursor;
        var pcm: [1]f32 = undefined;
        const reads = rig.file_source.read_calls;
        rig.render(&pcm);
        try t.expectApproxEqAbs(oracle(@intCast(Rig.origin + old_cursor)), pcm[0], 0.0002);
        try t.expectEqual(@as(u64, 1), rig.control.scheduled.transport_epoch);
        rig.render(&pcm);
        try t.expectApproxEqAbs(oracle(@intCast(Rig.origin + target)), pcm[0], 0.0002);
        try t.expectEqual(reads, rig.file_source.read_calls);
        const result = (try rig.control.pollResidentTransaction(ticket)).?;
        try t.expectEqual(.executed, result.outcome);
        try t.expectEqual(@as(u64, 384), result.frame);
        try t.expectEqual(@as(u64, 2), result.transport_epoch);
        try t.expect(result.physical.?.group.eql(rig.fresh.?));
        try t.expectEqual(target, result.physical.?.cursor);
        try t.expectEqual(@as(u64, 0), result.physical.?.loop_epoch);
        try rig.control.acknowledgeResidentTransaction(ticket);
    }
}

test "preview seek prepare requires Render-visible fresh PCM and rejects paused or stale outgoing without retaining" {
    const rig = try Rig.create();
    defer rig.close() catch @panic("seek preparation cleanup failed");
    try rig.start(37, false);
    const before_old = rig.control.prepared_groups[rig.old.?.index].references;
    const before_new = rig.control.prepared_groups[rig.fresh.?.index].references;
    var desc = try rig.descriptor(384);
    try t.expectError(error.TargetNotResident, rig.control.prepareResidentRestore(desc));
    rig.to(193);
    desc.seek_guard.?.mutation_epoch += 1;
    try t.expectError(error.InvalidState, rig.control.prepareResidentRestore(desc));
    desc.seek_guard.?.mutation_epoch -= 1;
    try rig.renderer.musicGroup(rig.old.?).?.pause(true);
    rig.to(194);
    try t.expectError(error.InvalidState, rig.control.prepareResidentRestore(desc));
    try t.expectEqual(before_old, rig.control.prepared_groups[rig.old.?.index].references);
    try t.expectEqual(before_new, rig.control.prepared_groups[rig.fresh.?.index].references);
    try t.expectEqual(tx.State.free, rig.control.resident_transaction_slot.state.load(.acquire));
}

test "preview seek actual gate rejects pause mutation gain stale source and real exhaustion atomically" {
    const Fault = enum { paused, mutated, gain, incarnation, empty_at_gate, ended, natural_terminal, tampered_guard };
    for (std.enums.values(Fault)) |fault| {
        const rig = try Rig.create();
        defer rig.close() catch @panic("seek rejected gate cleanup failed");
        try rig.start(37, true);
        const old_source = try rig.service.renderSource(rig.handles[0].?);
        const empty_at = 128 + old_source.ring.produced.load(.acquire);
        const at: u64 = switch (fault) {
            .empty_at_gate => empty_at,
            .ended => empty_at + 64,
            else => 384,
        };
        const ticket = try rig.control.prepareResidentRestore(try rig.descriptor(at));
        _ = try rig.submit(2, at, 2, .{ .resident_restore = .{ .transaction = ticket } });
        const old = rig.renderer.musicGroup(rig.old.?).?;
        switch (fault) {
            .paused => try old.pause(true),
            .mutated => {
                try old.pause(true);
                try old.pause(false);
            },
            .gain => old.ramp(0.5, 0),
            .incarnation => old.source_incarnation = 2,
            // Deliberate terminal-state injection through the group API. The
            // looping source cannot naturally finish without a raw mutation.
            .natural_terminal => old.stopAt(0, rig.renderer.renderFrame(), .natural),
            .tampered_guard => rig.control.resident_transaction_slot.desc.restore.seek_guard.?.mutation_epoch += 1,
            .empty_at_gate, .ended => {},
        }
        rig.to(at);
        const before_cursor = old.cursor;
        const fresh_source = try rig.service.renderSource(rig.handles[1].?);
        try t.expectEqual(@as(u64, 0), fresh_source.ring.consumed.load(.acquire));
        var pcm: [1]f32 = undefined;
        rig.render(&pcm);
        const result = (try rig.control.pollResidentTransaction(ticket)).?;
        try t.expectEqual(.rejected, result.outcome);
        try t.expectEqual(@as(u64, 1), rig.control.scheduled.transport_epoch);
        try t.expectEqual(@as(u64, 1), rig.control.scheduled.asset_generation);
        try t.expect(rig.renderer.musicGroup(rig.fresh.?) == null);
        try t.expect(!rig.control.prepared_groups[rig.fresh.?.index].render_pins_started.load(.acquire));
        try t.expectEqual(@as(u64, 0), fresh_source.ring.consumed.load(.acquire));
        if (fault == .paused) {
            try t.expect(old.paused);
            try t.expectEqual(before_cursor, old.cursor);
        } else if (fault == .empty_at_gate or fault == .ended or fault == .natural_terminal) {
            try t.expectEqual(rt.music_group.State.finished, old.state);
            try t.expectEqual(if (fault == .natural_terminal) rt.music_group.TerminalReason.natural else rt.music_group.TerminalReason.underrun, old.terminal.reason);
        } else {
            try t.expectEqual(rt.music_group.State.playing, old.state);
            try t.expect(old.cursor != before_cursor);
        }
        try rig.control.acknowledgeResidentTransaction(ticket);
    }
}

test "ordinary stream restore keeps its paused outgoing and Ready admission" {
    for ([_]bool{ false, true }) |ready| {
        const rig = try Rig.create();
        defer rig.close() catch @panic("ordinary restore compatibility cleanup failed");
        var desc: tx.RestoreDesc = undefined;
        if (ready) {
            rig.fresh = try rig.group(1, 37);
            try rig.fill(1);
            rig.to(1);
            desc = .{ .profile = .stream_direct_v1, .bank_generation = 1, .expected_transport_epoch = 1, .new_transport_epoch = 2, .install_frame = 384, .replacement = rig.fresh };
        } else {
            try rig.start(37, true);
            try rig.renderer.musicGroup(rig.old.?).?.pause(true);
            rig.to(194);
            desc = try rig.descriptor(384);
            desc.seek_guard = null;
        }
        const ticket = try rig.control.prepareResidentRestore(desc);
        _ = try rig.submit(2, 384, 2, .{ .resident_restore = .{ .transaction = ticket } });
        rig.to(385);
        try t.expectEqual(.executed, (try rig.control.pollResidentTransaction(ticket)).?.outcome);
        try rig.control.acknowledgeResidentTransaction(ticket);
    }
}

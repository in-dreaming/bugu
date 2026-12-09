//! New actual Control/Render group-terminal consumers for the stinger owner.
//! Source-only until this separately registered root has been executed.
const std = @import("std");
const audio = @import("bugu_audio");
const rt = audio.runtime;
const groups = audio.mixer.music_group;
const ch = @import("sme-channels");
const streaming = @import("sme-streaming");
const opus = @import("sme-opus");
const indexer = @import("sme-stream-index");
const fixtures = @import("sme-opus-fixtures");
const a = std.testing.allocator;
const t = std.testing;

const Rig = struct {
    control: *rt.ControlRuntime,
    renderer: *rt.RuntimeRenderer,
    owner: rt.SampleOwner,
    samples: [256]f32 = @splat(0.25),
    next_plan: u64 = 1,
    shut: bool = false,
    fn create() !*Rig {
        const self = try a.create(Rig);
        errdefer a.destroy(self);
        const control = try rt.ControlRuntime.create(a);
        errdefer a.destroy(control);
        const renderer = try a.create(rt.RuntimeRenderer);
        errdefer a.destroy(renderer);
        self.* = .{ .control = control, .renderer = renderer, .owner = undefined };
        self.owner = try rt.SampleOwner.init(&self.samples);
        renderer.* = try rt.RuntimeRenderer.initWithLayout(control, 48000, ch.mono);
        return self;
    }
    fn group(self: *Rig, frames: u64, loop: bool, source: ?streaming.Source) !rt.GroupHandle {
        return self.control.prepareMusicGroup(.{ .segment = 11, .generation = 1, .layout = ch.mono, .segment_frames = frames, .loop = if (loop) .{ .start = 0, .end = frames } else null, .layers = &.{.{ .owner = &self.owner, .stream = source, .layout = ch.mono, .generation = 1, .authored = .{ .layer_id = 12, .protection = .stinger } }} }, ch.mono, 48000);
    }
    fn submit(self: *Rig, at: u64, payload: rt.ScheduledPayload) !rt.scheduler.Handle {
        const plan = self.next_plan;
        self.next_plan += 1;
        const command: rt.ScheduledCommand = .{ .identity = .{ .command_id = plan, .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(1), .plan_id = @enumFromInt(plan), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(1), .asset_generation = @enumFromInt(1) }, .phase_order = 0, .execute_frame = at, .group_id = plan }, .payload = payload };
        const block = try self.control.prepareSchedule(at, at + 1, &.{command});
        errdefer self.control.releaseSchedule(block) catch {};
        try self.control.submitSchedule(block);
        _ = try self.control.controlTick(rt.max_control_drain);
        return block;
    }
    fn success(self: *Rig, block: rt.scheduler.Handle) !void {
        const result = (try self.control.scheduleResult(block)) orelse return error.TestUnexpectedResult;
        try t.expect(result.count != 0);
        for (result.receipts[0..result.count]) |receipt| try t.expectEqual(.none, receipt.reason);
        try self.control.releaseSchedule(block);
    }
    fn render(self: *Rig, pcm: []f32) void {
        self.renderer.render(pcm, @intCast(pcm.len), 1);
    }
    fn to(self: *Rig, frame: u64) void {
        var pcm: [64]f32 = undefined;
        while (self.renderer.renderFrame() < frame) self.render(pcm[0..@min(pcm.len, frame - self.renderer.renderFrame())]);
    }
    fn shutdown(self: *Rig) !void {
        if (!self.shut) {
            try self.control.submitShutdown();
            _ = try self.control.controlTick(rt.max_control_drain);
            self.shut = true;
        }
    }
    fn close(self: *Rig) !void {
        try self.shutdown();
        self.to(self.renderer.renderFrame() + 128);
        _ = try self.control.controlTick(rt.max_control_drain);
        try self.control.destroy();
        self.owner.retire();
        try t.expect(self.owner.canDestroy());
        a.destroy(self.renderer);
        a.destroy(self.control);
        a.destroy(self);
    }
};
const Start = struct {
    block: rt.scheduler.Handle,
    frame: u64,
    fn success(self: Start, rig: *Rig) !void {
        const result = (try rig.control.scheduleResult(self.block)) orelse return error.TestUnexpectedResult;
        try t.expectEqual(@as(usize, 1), result.count);
        try t.expectEqual(self.frame, result.receipts[0].effective_frame);
        try rig.success(self.block);
    }
};
fn phaseStart(rig: *Rig, group: rt.GroupHandle) !Start {
    const frame = try rig.control.earliestPlanFrame();
    const block = try rig.submit(frame, .{ .group_start = .{ .group = group } });
    // The scheduler's actual minimum frontier is deliberately retained. Test
    // source-relative PCM only after independently submitted graph time.
    var silent: [64]f32 = undefined;
    while (rig.renderer.renderFrame() < frame) {
        const count = @min(silent.len, frame - rig.renderer.renderFrame());
        rig.render(silent[0..count]);
        try expectPCM(silent[0..count], 0);
    }
    try t.expect((try rig.control.scheduleResult(block)) == null);
    try t.expect((try rig.control.musicGroupTerminal(group)) == null);
    return .{ .block = block, .frame = frame };
}
fn expectPCM(pcm: []const f32, value: f32) !void {
    for (pcm) |sample| try t.expectEqual(@as(u32, @bitCast(value)), @as(u32, @bitCast(sample)));
}

test "natural terminal retains exact Control incarnation across same Render slot reuse" {
    const rig = try Rig.create();
    defer rig.close() catch unreachable;
    const old = try rig.group(8, false, null);
    const first = try phaseStart(rig, old);
    var pcm: [16]f32 = undefined;
    rig.render(&pcm);
    try expectPCM(pcm[0..8], 0.25);
    try expectPCM(pcm[8..], 0);
    const terminal = (try rig.control.musicGroupTerminal(old)).?;
    try t.expectEqualDeep(old, terminal.group);
    try t.expectEqual(.natural, terminal.reason);
    try t.expectEqual(first.frame + 8, terminal.boundary_frame);
    try t.expectEqual(@as(?u64, first.frame + 7), terminal.last_sample_frame);
    // The actual phase still retains its prepared-group reference. Publishing a
    // terminal cell cannot override that independent resource obligation.
    try t.expectError(error.InvalidState, rig.control.releaseMusicGroup(old));
    try first.success(rig);
    rig.render(&pcm);
    try expectPCM(&pcm, 0);
    try t.expectEqualDeep(terminal, (try rig.control.musicGroupTerminal(old)).?);
    const fresh = try rig.group(256, true, null);
    const at = try rig.control.earliestPlanFrame();
    const second = try rig.submit(at, .{ .group_start = .{ .group = fresh } });
    rig.to(at + 1);
    try rig.success(second);
    // Test-only exclusive Render inspection establishes real slot reuse; the
    // public Control query below never dereferences mutable Mixer state.
    try t.expectEqual(fresh.generation, rig.renderer.mixer.groups[0].handle.generation);
    try t.expectEqualDeep(terminal, (try rig.control.musicGroupTerminal(old)).?);
    try t.expect((try rig.control.musicGroupTerminal(fresh)) == null);
}

test "zero release has an exclusive stop boundary and no sample at that frame" {
    const rig = try Rig.create();
    defer rig.close() catch unreachable;
    const group = try rig.group(256, true, null);
    const start = try phaseStart(rig, group);
    var pcm: [16]f32 = undefined;
    rig.render(&pcm);
    try expectPCM(&pcm, 0.25);
    try start.success(rig);
    const at = try rig.control.earliestPlanFrame();
    const stop = try rig.submit(at, .{ .group_stop = .{ .group = group, .release_frames = 0 } });
    rig.to(at);
    try t.expect((try rig.control.musicGroupTerminal(group)) == null);
    rig.render(&pcm);
    try expectPCM(&pcm, 0);
    try rig.success(stop);
    const terminal = (try rig.control.musicGroupTerminal(group)).?;
    try t.expectEqual(.stopped, terminal.reason);
    try t.expectEqual(at, terminal.boundary_frame);
    try t.expectEqual(@as(?u64, at - 1), terminal.last_sample_frame);
}

test "shutdown terminal comes from actual release PCM rather than a request frame" {
    const rig = try Rig.create();
    defer rig.close() catch unreachable;
    const group = try rig.group(256, true, null);
    const start = try phaseStart(rig, group);
    var pcm: [16]f32 = undefined;
    rig.render(&pcm);
    try expectPCM(&pcm, 0.25);
    try start.success(rig);
    const at = rig.renderer.renderFrame();
    try rig.shutdown();
    try t.expect((try rig.control.musicGroupTerminal(group)) == null);
    rig.render(&pcm);
    try expectPCM(pcm[0..1], 0.25);
    try expectPCM(pcm[1..], 0);
    const terminal = (try rig.control.musicGroupTerminal(group)).?;
    try t.expectEqual(.shutdown, terminal.reason);
    try t.expectEqual(at + 1, terminal.boundary_frame);
    try t.expectEqual(@as(?u64, at), terminal.last_sample_frame);
}

test "released and reused Control incarnation cannot observe the previous terminal" {
    const rig = try Rig.create();
    defer rig.close() catch unreachable;
    const old = try rig.group(8, false, null);
    const start = try phaseStart(rig, old);
    var pcm: [16]f32 = undefined;
    rig.render(&pcm);
    try expectPCM(pcm[0..8], 0.25);
    try start.success(rig);
    _ = try rig.control.controlTick(rt.max_control_drain);
    try rig.control.releaseMusicGroup(old);
    try t.expectError(error.StaleInstance, rig.control.musicGroupTerminal(old));
    const fresh = try rig.group(8, false, null);
    try t.expectEqual(old.index, fresh.index);
    try t.expect(old.generation != fresh.generation);
    try t.expectError(error.StaleInstance, rig.control.musicGroupTerminal(old));
    try t.expect((try rig.control.musicGroupTerminal(fresh)) == null);
    try t.expectEqual(@sizeOf(groups.TerminalCell) * groups.max_groups, rt.music_group_terminal_bytes);
    try t.expectEqual(@sizeOf(groups.TerminalWriter) * groups.max_groups, rt.music_group_terminal_render_bytes);
    std.debug.print("GROUP_TERMINAL_ABI cell={d} cells={d} writer={d} writers={d}\n", .{ @sizeOf(groups.TerminalCell), rt.music_group_terminal_bytes, @sizeOf(groups.TerminalWriter), rt.music_group_terminal_render_bytes });
}

const Media = struct {
    index: indexer.Index,
    asset: streaming.Asset = undefined,
    service: *streaming.Service,
    handle: ?streaming.Handle = null,
    reads: usize = 0,
    fn read(raw: *anyopaque, offset: u64, destination: []u8) opus.Error!void {
        const self: *Media = @ptrCast(@alignCast(raw));
        self.reads += 1;
        const encoded = fixtures.cases[0].encoded;
        if (offset > encoded.len or destination.len > encoded.len - offset) return error.TruncatedContainer;
        @memcpy(destination, encoded[@intCast(offset)..][0..destination.len]);
    }
    fn create() !*Media {
        const self = try a.create(Media);
        errdefer a.destroy(self);
        var index = try indexer.build(a, fixtures.cases[0].encoded, .{});
        errdefer index.deinit();
        const service = try streaming.Service.create(a, .{ .max_streams = 4, .job_capacity = 4, .completion_capacity = 4, .ring_frames = 1024, .decode_chunk_frames = 128, .critical_frames = 64, .low_frames = 256, .high_frames = 768, .max_encoded_chunk_bytes = 65536 });
        self.* = .{ .index = index, .service = service };
        self.asset = .{ .sound_index = 0, .sound = .{ .key = .{ .id = 11 }, .storage = .streaming, .layout = index.info.layout, .channels = index.info.channels, .channel_mask = index.info.channel_mask, .frames = index.info.audible_frames, .blob_length = fixtures.cases[0].encoded.len, .audio_hash = index.encoded_hash, .chunks = .{ .count = @intCast(index.chunks.len) }, .seeks = .{ .count = @intCast(index.seeks.len) } }, .codec = index.info.codec(@splat(1)), .info = index.info, .chunks = index.chunks, .seeks = index.seeks, .source = .{ .context = self, .length = fixtures.cases[0].encoded.len, .read_at = read } };
        return self;
    }
    fn source(self: *Media, control: *rt.ControlRuntime) !streaming.Source {
        try control.attachStreaming(self.service, null);
        const handle = try self.service.open(&self.asset, .{ .generation = 1, .transport_epoch = 1, .group = 1, .layer = 12, .start_cursor = 0 });
        self.handle = handle;
        _ = (try self.service.request(handle)).?;
        _ = (try self.service.workerOne()).?;
        _ = try control.controlTick(rt.max_control_drain);
        // Deliberately no second Worker job: Render consumes exactly the real
        // decoded128 frames, then reports a genuine required-source underrun.
        return self.service.renderSource(handle);
    }
    fn close(self: *Media) !void {
        if (self.handle) |handle| try self.service.close(handle);
        try self.service.destroy();
        self.asset.retire();
        try t.expect(self.asset.canDestroy());
        self.index.deinit();
        a.destroy(self);
    }
};

test "real Opus starvation publishes exact pre-capture terminal and keeps source leases until group drain" {
    const media = try Media.create();
    defer media.close() catch unreachable;
    const rig = try Rig.create();
    defer rig.close() catch unreachable;
    const source = try media.source(rig.control);
    // This descriptor is an actual source token, never resident PCM relabeled
    // as a stream; source bytes come only from the Worker reader above.
    rig.owner.retire();
    try t.expect(rig.owner.canDestroy());
    rig.owner = rt.SampleOwner.initStreamToken();
    const group = try rig.group(256, false, source);
    const start = try phaseStart(rig, group);
    const reads = media.reads;
    var pcm: [256]f32 = undefined;
    rig.render(&pcm);
    try t.expectEqual(reads, media.reads);
    try t.expectEqual(@as(u64, 128), source.ring.consumed.load(.acquire));
    var peak: f32 = 0;
    for (pcm[0..128]) |sample| peak = @max(peak, @abs(sample));
    try t.expect(peak > 0.001);
    try expectPCM(pcm[128..], 0);
    const terminal = (try rig.control.musicGroupTerminal(group)).?;
    try t.expectEqual(.underrun, terminal.reason);
    try t.expectEqual(start.frame + 128, terminal.boundary_frame);
    try t.expectEqual(@as(?u64, start.frame + 127), terminal.last_sample_frame);
    try t.expect(source.ring.references.load(.acquire) != 0);
    try t.expectError(error.DrainPending, media.service.close(media.handle.?));
    try start.success(rig);
    rig.render(&pcm);
    try expectPCM(&pcm, 0);
    try t.expectEqualDeep(terminal, (try rig.control.musicGroupTerminal(group)).?);
}

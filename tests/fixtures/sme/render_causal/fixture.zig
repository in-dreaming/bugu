//! Test-only setup requests for a narrow direct-Render causal cut. Every run
//! opens and decodes the same original Opus asset through the real Service.
//! No original owner, scheduler slot, Worker timing, decoded PCM, or receipt is
//! input to construction. This is not bank-directed playback or a device test.
const std = @import("std");
pub const audio = @import("bugu_audio");
pub const rt = audio.runtime;
pub const music = audio.music;
pub const streaming = rt.streaming;
const opus = @import("sme-opus");
const indexer = @import("sme-stream-index");
const fixtures = @import("sme-opus-fixtures");
const t = std.testing;
const a = t.allocator;
pub const quantum = 32;
pub const calls = 8;
pub const samples = quantum * calls * 2;
pub const Setup = struct {
    /// Both values are independently rendered from frame zero on each owner.
    prelude_frames: u32 = 32,
    gains: [2]f32 = .{ 0.125, 0.5 },
};

pub const Source = struct {
    bytes: []const u8 = fixtures.cases[1].encoded,
    reads: usize = 0,
    bytes_read: usize = 0,
    max_end: u64 = 0,
    fn read(raw: *anyopaque, offset: u64, out: []u8) opus.Error!void {
        const self: *Source = @ptrCast(@alignCast(raw));
        if (offset > self.bytes.len or out.len > self.bytes.len - offset) return error.TruncatedContainer;
        self.reads += 1;
        self.bytes_read += out.len;
        self.max_end = @max(self.max_end, offset + out.len);
        @memcpy(out, self.bytes[@intCast(offset)..][0..out.len]);
    }
    fn reader(self: *Source) opus.ByteSource {
        return .{ .context = self, .length = self.bytes.len, .read_at = read };
    }
};

pub fn identity(plan: u64, phase: u32, id: u64, frame: u64) rt.scheduler.CommandIdentity {
    return .{ .command_id = id, .token = .{ .context = @enumFromInt(1), .transport_epoch = @enumFromInt(1), .plan_id = @enumFromInt(plan), .plan_epoch = @enumFromInt(1), .phase_id = @enumFromInt(@as(u64, phase) + 1), .asset_generation = @enumFromInt(1) }, .phase_order = phase, .execute_frame = frame, .group_id = id };
}
pub const Batch = struct {
    slot: u16,
    generation: u64,
    id: u64,
    prepared_hash: [32]u8,
    hash: [32]u8,
    command: rt.scheduler.CommandIdentity,
    sequence: u64,
};
pub const Cleanup = struct { sample_leases: u64, live_instances: u64, voices: usize, asset_references: u32 };

pub const Fixture = struct {
    control: *rt.ControlRuntime,
    renderer: *rt.RuntimeRenderer,
    owner: *music.MusicRuntime,
    service: *streaming.Service,
    source: Source = .{},
    index: indexer.Index,
    asset: streaming.Asset,
    stream: streaming.Handle,
    token: rt.SampleOwner = rt.SampleOwner.initStreamToken(),
    group: rt.GroupHandle,
    blocks: [2]rt.scheduler.Handle,
    batches: [2]Batch,
    origin: u64,
    initial_gate: u64,
    initial_sequence: u64,
    worker_job: u64,
    worker_elapsed_ns: u64,
    prelude_nonzero: bool = false,
    finished: bool = false,

    pub fn create(setup: Setup) !*Fixture {
        if (setup.prelude_frames != 32 and setup.prelude_frames != 1024) return error.UnsupportedCut;
        const self = try a.create(Fixture);
        errdefer a.destroy(self);
        self.source = .{};
        self.token = rt.SampleOwner.initStreamToken();
        self.prelude_nonzero = false;
        self.finished = false;
        self.control = try rt.ControlRuntime.create(a);
        errdefer a.destroy(self.control);
        self.renderer = try a.create(rt.RuntimeRenderer);
        errdefer a.destroy(self.renderer);
        self.renderer.initInPlace(self.control, 48_000);
        self.owner = try music.MusicRuntime.createV1(a, self.control, self.renderer, .{ .kind = .offline, .control_driver = .integrated, .quantum_frames = quantum, .streaming_reservation = .release_profile, .seed = 26 });
        self.service = self.owner.owned_streaming.?;
        var have_index = false;
        var opened: ?streaming.Handle = null;
        var group: ?rt.GroupHandle = null;
        var prepared: [3]rt.scheduler.Handle = undefined;
        var prepared_count: usize = 0;
        errdefer self.abortConstruction(have_index, opened, group, prepared[0..prepared_count]);
        self.index = try indexer.build(a, self.source.bytes, .{ .interval_frames = 4800, .target_chunk_bytes = 1200, .max_chunk_bytes = 65536 });
        have_index = true;
        self.asset = .{ .sound_index = 0, .sound = .{ .key = .{ .id = 11 }, .storage = .streaming, .layout = self.index.info.layout, .channels = self.index.info.channels, .channel_mask = self.index.info.channel_mask, .frames = self.index.info.audible_frames, .blob_length = self.source.bytes.len, .audio_hash = self.index.encoded_hash, .chunks = .{ .count = @intCast(self.index.chunks.len) }, .seeks = .{ .count = @intCast(self.index.seeks.len) } }, .codec = self.index.info.codec(@splat(1)), .info = self.index.info, .chunks = self.index.chunks, .seeks = self.index.seeks, .source = self.source.reader() };
        self.stream = try self.service.open(&self.asset, .{ .generation = 1, .transport_epoch = 1, .group = 21, .layer = 31, .deadline_frame = 0 });
        opened = self.stream;
        _ = (try self.service.request(self.stream)) orelse return error.MissingWorkerJob;
        try t.expect(try self.owner.workerOneV1());
        try self.pump();
        self.group = try self.control.prepareMusicGroup(.{ .segment = 1, .generation = 1, .layout = rt.channel_layout.stereo, .layers = &.{.{ .owner = &self.token, .layout = rt.channel_layout.stereo, .generation = 1, .stream = try self.service.renderSource(self.stream) }} }, rt.channel_layout.stereo, 48_000);
        group = self.group;
        const start = try self.control.prepareSchedule(0, 1, &.{.{ .identity = identity(1, 0, 1, 0), .payload = .{ .group_start = .{ .group = self.group } } }});
        prepared[prepared_count] = start;
        prepared_count += 1;
        try self.control.submitSchedule(start);
        try self.pump();
        // Prepare while the legitimate initial planning horizon is still zero.
        // The cut's queued FIFO requests are submitted only after the prelude.
        self.origin = setup.prelude_frames;
        // Independent one-phase plans avoid uncaptured shared-plan cancellation
        // scans. A late block can cancel only itself, never the other block.
        for (&self.blocks, &self.batches, 0..) |*handle, *batch, i| {
            const command: rt.ScheduledCommand = .{ .identity = identity(i + 2, 0, i + 2, self.origin), .payload = .{ .bus = .{ .bus = .music, .gain = setup.gains[i], .ramp_frames = 1 } } };
            handle.* = try self.control.prepareSchedule(self.origin, self.origin + 256, &.{command});
            prepared[prepared_count] = handle.*;
            prepared_count += 1;
            const actual = &self.control.scheduled.slots[handle.index].block;
            batch.* = .{ .slot = handle.index, .generation = handle.generation, .id = actual.id, .prepared_hash = actual.content_hash, .hash = actual.content_hash, .command = actual.commands[0].identity, .sequence = actual.commands[0].sequence };
        }
        var pcm: [quantum * 2]f32 = undefined;
        for (0..setup.prelude_frames / quantum) |_| {
            self.renderer.render(&pcm, quantum, 2);
            for (pcm) |v| if (v != 0) {
                self.prelude_nonzero = true;
            };
        }
        try t.expect(self.prelude_nonzero);
        try self.pump();
        const started = (try self.control.scheduleResult(start)) orelse return error.MissingStartupReceipt;
        try t.expectEqual(@as(u16, 1), started.count);
        try t.expectEqual(@as(u64, 0), started.receipts[0].executed_frame);
        try self.control.releaseSchedule(start);
        // The startup block is now retired; construction cleanup retains only
        // the two still-owned blocks. Neither is reused in the measured cut.
        prepared[0] = self.blocks[0];
        prepared[1] = self.blocks[1];
        prepared_count = 2;
        for (self.blocks) |handle| try self.control.submitSchedule(handle);
        self.origin = self.renderer.renderFrame();
        self.initial_gate = self.control.scheduled.gate_number;
        self.initial_sequence = self.renderer.callObservation().sequence;
        try t.expect(self.blocks[0].index < self.blocks[1].index);
        self.worker_job = (try self.service.request(self.stream)) orelse return error.MissingWorkerJob;
        try t.expect(try self.owner.workerOneV1());
        const pending = self.service.slots[self.stream.index].pending_job orelse return error.MissingWorkerJob;
        const job = &self.service.jobs[pending];
        try t.expectEqual(.completed, job.state.load(.acquire));
        self.worker_elapsed_ns = job.elapsed_ns;
        try t.expect(!self.service.replay_mode);
        try t.expectEqual(@as(u64, 1), self.service.publicationFrontier());
        try t.expectEqual(@as(u64, 1), self.service.publication_read.load(.acquire));
        return self;
    }

    fn abortConstruction(self: *Fixture, have_index: bool, opened: ?streaming.Handle, group: ?rt.GroupHandle, blocks: []const rt.scheduler.Handle) void {
        // Construction is single-threaded and no observer is attached yet.
        // Retire through real shutdown/Render/Control instead of freeing live
        // decoders, queued commands, group pins, or sample leases on an error.
        self.owner.shutdown() catch unreachable;
        for (0..10) |_| self.pump() catch unreachable;
        var pcm: [1024]f32 = undefined;
        self.renderer.render(&pcm, 512, 2);
        for (0..2) |_| self.pump() catch unreachable;
        for (blocks) |block| self.control.releaseSchedule(block) catch unreachable;
        if (group) |handle| self.control.releaseMusicGroup(handle) catch unreachable;
        if (opened) |handle| self.service.close(handle) catch unreachable;
        self.token.retire();
        _ = self.owner.destroyQuiescent() catch unreachable;
        if (have_index) self.index.deinit();
    }

    pub fn pump(self: *Fixture) !void {
        _ = try self.control.controlTickV1(rt.max_control_drain);
    }

    pub fn finish(self: *Fixture) !Cleanup {
        self.control.scheduled.test_hook = null;
        self.control.scheduled.test_publication_hook = null;
        self.service.test_publication_hook = null;
        // All test producer threads must have joined before entering here.
        try self.owner.shutdown();
        for (0..10) |_| try self.pump();
        var pcm: [512 * 2]f32 = undefined;
        self.renderer.render(&pcm, 512, 2);
        for (0..2) |_| try self.pump();
        for (self.blocks) |block| try self.control.releaseSchedule(block);
        try self.control.releaseMusicGroup(self.group);
        try self.service.close(self.stream);
        self.token.retire();
        const voices = self.renderer.activeVoiceCount();
        const references = self.asset.references.load(.acquire);
        const report = try self.owner.destroyQuiescent();
        try t.expect(self.token.canDestroy());
        self.asset.retire();
        try t.expect(self.asset.canDestroy());
        const result: Cleanup = .{ .sample_leases = report.sample_leases, .live_instances = report.live_instances, .voices = voices, .asset_references = references };
        try t.expectEqualDeep(Cleanup{ .sample_leases = 0, .live_instances = 0, .voices = 0, .asset_references = 1 }, result);
        self.index.deinit();
        a.destroy(self.renderer);
        a.destroy(self.control);
        a.destroy(self);
        return result;
    }
};

//! Original long-media input for TASK-009 consumer tests. This is not a bank
//! robustness test: the real media Pipeline is used only to produce Sound,
//! Codec, Chunk and Seek rows. Musical tables remain the caller's responsibility.
const std = @import("std");
const s = @import("sme-bank").schema;
const opus = @import("sme-opus");
const compiler = @import("sme-compiler");
const pipeline = @import("sme-media-pipeline");
const streaming = @import("sme-streaming");
const trace = @import("sme-trace");

pub const frames: u64 = 700_800;
pub const channels: u8 = 6;
pub const decoded_bytes: u64 = frames * channels * @sizeOf(f32);
pub const resident_limit_bytes: u64 = 16 * 1024 * 1024;
// At 48 kHz, 120 BPM and PPQ 9,600 this duration is exactly 280,320 ticks.
pub const ticks_120_bpm_ppq_9600: u64 = 280_320;
pub const sound_index: u32 = 0;

/// A stable caller-owned source. Bytes are owned by LongMedia.produced; no full
/// decoded PCM is retained. Counters describe actual worker/preparation ReadAt.
pub const MemorySource = struct {
    bytes: []const u8,
    read_calls: usize = 0,
    max_read_bytes: usize = 0,
    fail_reads: bool = false,

    fn read(context: *anyopaque, offset: u64, destination: []u8) opus.Error!void {
        const self: *MemorySource = @ptrCast(@alignCast(context));
        self.read_calls += 1;
        self.max_read_bytes = @max(self.max_read_bytes, destination.len);
        if (self.fail_reads or offset > self.bytes.len or destination.len > self.bytes.len - offset) return error.TruncatedContainer;
        @memcpy(destination, self.bytes[@intCast(offset)..][0..destination.len]);
    }
    pub fn source(self: *MemorySource) opus.ByteSource {
        return .{ .context = self, .length = self.bytes.len, .read_at = read };
    }
};

const CompilerSource = struct {
    bytes: []const u8,
    fn read(context: *anyopaque, allocator: std.mem.Allocator, _: compiler.SoundSource, limit: usize) pipeline.Error![]u8 {
        const self: *CompilerSource = @ptrCast(@alignCast(context));
        if (self.bytes.len > limit) return error.ResourceLimitExceeded;
        return allocator.dupe(u8, self.bytes);
    }
};

/// Heap-stable ownership bundle. Do not copy or move its value. `asset` may be
/// opened repeatedly with distinct segment/cue/occurrence start cursors. Every
/// open stream borrows this exact Asset and the producer tables/source under it.
/// Service is borrowed, not owned. Close handles and release every render lease
/// and publication receipt before destroy(); failed destroy leaves this intact.
pub const LongMedia = struct {
    allocator: std.mem.Allocator,
    encoded: opus.Encoded,
    produced: compiler.OwnedIR,
    source: MemorySource,
    asset: streaming.Asset,

    pub fn create(allocator: std.mem.Allocator, service: *streaming.Service) !*LongMedia {
        var encoder = try opus.Encoder.prepare(allocator, .surround_5_1);
        defer encoder.deinit();
        var block: [480 * @as(usize, channels)]f32 = undefined;
        var at: usize = 0;
        while (at < frames) {
            const count: usize = @intCast(@min(480, frames - at));
            for (0..count) |f| for (0..channels) |c| {
                const period = 211 + 13 * c;
                block[f * channels + c] = @as(f32, @floatFromInt(@as(i32, @intCast((at + f) % period)) - @as(i32, @intCast(period / 2)))) / 8192;
            };
            try encoder.encode(block[0 .. count * channels]);
            at += count;
        }
        var encoded = try encoder.finalize();
        errdefer encoded.deinit();
        var ast = try compiler.parse(allocator, source_text);
        defer ast.deinit();
        var source_bytes: CompilerSource = .{ .bytes = encoded.bytes };
        const producer: pipeline.Pipeline = .{
            .resolver = .{ .context = &source_bytes, .read = CompilerSource.read },
            .seek_interval_frames = 4800,
            .target_chunk_bytes = 8192,
        };
        var produced = try producer.compile(allocator, &ast);
        errdefer produced.deinit();
        const produced_tables = produced.ir.tables;
        if (produced_tables.sounds.len != 1 or produced.storage_decisions.len != 1) return error.InvalidFixtureMedia;
        const sound_row = produced_tables.sounds[sound_index];
        const decision = produced.storage_decisions[0];
        if (sound_row.storage != .streaming or sound_row.frames != frames or sound_row.channels != channels or sound_row.layout != .surround_5_1 or sound_row.channel_mask != 63 or !decision.forced_streaming or decision.decoded_bytes != decoded_bytes or decoded_bytes <= resident_limit_bytes or sound_row.chunks.count <= 1 or sound_row.seeks.count <= 1) return error.InvalidFixtureMedia;
        const self = try allocator.create(LongMedia);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .encoded = encoded,
            .produced = produced,
            .source = .{ .bytes = produced_tables.blob[@intCast(sound_row.blob_offset)..][0..@intCast(sound_row.blob_length)] },
            .asset = undefined,
        };
        // Derive OpusHead/mapping/pre-skip/EOS from authenticated real source
        // chunks rather than constructing opaque decoder metadata ourselves.
        self.asset = try service.prepareAsset(.{
            .sound_index = sound_index,
            .sound = sound_row,
            .codec = produced_tables.codecs[sound_row.codec],
            .chunks = produced_tables.chunks[sound_row.chunks.first..][0..sound_row.chunks.count],
            .seeks = produced_tables.seeks[sound_row.seeks.first..][0..sound_row.seeks.count],
            .source = self.source.source(),
        });
        return self;
    }

    pub fn sound(self: *const LongMedia) s.Sound {
        return self.asset.sound;
    }
    pub fn tables(self: *const LongMedia) s.Tables {
        return self.produced.ir.tables;
    }
    pub fn open(self: *LongMedia, service: *streaming.Service, options: streaming.stream.Open) !streaming.Handle {
        return service.open(&self.asset, options);
    }
    pub fn destroy(self: *LongMedia) !void {
        // Do not retire on a failed destruction: the caller may still need to
        // open/recover another stream while settling its existing ownership.
        if (self.asset.retired.load(.acquire) or self.asset.references.load(.acquire) != 1) return error.DrainPending;
        self.asset.retire();
        std.debug.assert(self.asset.canDestroy());
        self.produced.deinit();
        self.encoded.deinit();
        const allocator = self.allocator;
        allocator.destroy(self);
    }
};

/// Small bounded actual Service profile, sufficient for separate source/fill/
/// target occurrences without retaining the long asset as decoded PCM.
pub fn profile() streaming.StreamCapacityProfile {
    return .{
        .max_streams = 8,
        .job_capacity = 8,
        .completion_capacity = 8,
        .visibility_capacity = 128,
        .ring_frames = 4096,
        .decode_chunk_frames = 512,
        .critical_frames = 256,
        .low_frames = 1024,
        .high_frames = 3072,
        .max_encoded_chunk_bytes = 65536,
    };
}

/// Control positions for a standalone test. This never advances a render
/// frontier: attached callers supply their actual completed-render frame.
pub const Positions = struct {
    frame: u64 = 0,
    tick: u64 = 1,
    pub fn next(self: *Positions) trace.schema.Position {
        const result: trace.schema.Position = .{ .accepted_control_frame = self.frame, .control_tick = self.tick, .input_order = 0 };
        self.tick += 1;
        return result;
    }
};

pub const FillResult = struct {
    accepted_jobs: u32 = 0,
    accepted_frames: u64 = 0,
    last: ?streaming.stream.Accepted = null,
};

/// Exclusive standalone Control/worker pump. Requires an unattached Service
/// and no other outstanding jobs. Attached-runtime tests instead call workerOne
/// and their real ControlRuntime.controlTick, retaining scheduler-owned batch
/// IDs and its completed-frontier observations. No throughput is fabricated.
pub fn fillUnattached(service: *streaming.Service, handle: streaming.Handle, positions: *Positions) !FillResult {
    if (service.runtime_attached or service.replay_mode or service.free_job_count != service.jobs.len) return error.InvalidState;
    var result: FillResult = .{};
    const bound = service.profile.high_frames / service.profile.decode_chunk_frames + 2;
    while (try service.request(handle)) |job| {
        if (result.accepted_jobs >= bound) return error.InvalidFixtureProgress;
        if ((try service.workerOne()) != job) return error.InvalidFixtureProgress;
        const accepted = (try service.acceptCompleted(positions.next())) orelse return error.InvalidFixtureProgress;
        if (accepted.stale or !std.meta.eql(accepted.handle, handle) or accepted.input.payload.worker.job != job or accepted.input.payload.worker.state != .ready) return error.WorkerDidNotProducePcm;
        result.accepted_jobs += 1;
        result.accepted_frames += accepted.input.payload.worker.available_frames;
        result.last = accepted;
    }
    return result;
}

/// Real readiness, including the actual source window, immutable identity and
/// unknown/measured estimate. Never substitute transient Ring.available().
/// For attached services position.accepted_control_frame must match the actual
/// completed frontier; InvalidState is a retryable observation, not readiness.
pub fn observe(service: *streaming.Service, handle: streaming.Handle, position: trace.schema.Position, context: u64, control_epoch: u64) !trace.Input {
    return service.readiness(handle, position, context, control_epoch);
}

/// Exclusive host-quiescent standalone cleanup. Pass every open handle, after
/// releasing all render/group leases. This accepts actual cancelled jobs before
/// close; it does not force-release ring leases or invent visibility receipts.
pub fn closeUnattached(service: *streaming.Service, handles: []const streaming.Handle, positions: *Positions) !void {
    if (service.runtime_attached or service.replay_mode) return error.InvalidState;
    for (handles) |handle| try service.cancel(handle);
    while (try service.workerOne() != null) {}
    while (try service.acceptCompleted(positions.next()) != null) {}
    for (handles) |handle| try service.close(handle);
}

/// Receipt acknowledgement only. The caller already ran the actual render gate
/// and should record receipts itself instead when asserting replay evidence.
pub fn drainVisibilityReceipts(service: *streaming.Service) u32 {
    var count: u32 = 0;
    while (service.pollVisibility() != null) count += 1;
    return count;
}

const source_text =
    \\schema="bugu.music.source/v1"
    \\generation=1
    \\initial_state="idle"
    \\profile="stream"
    \\required_capabilities=["core","streaming"]
    \\[[states]]
    \\id="idle"
    \\[[platforms]]
    \\id="stream"
    \\resident_limit_bytes=16777216
    \\profile_hash="1111111111111111111111111111111111111111111111111111111111111111"
    \\[[sounds]]
    \\id="planner-long-six"
    \\source="planner-long-six.opus"
    \\layout="surround_5_1"
    \\channels=6
    \\channel_mask=63
    \\[[segments]]
    \\id="planner-media-segment"
    \\storage="resident"
    \\layers={first=0,count=1}
    \\[[layers]]
    \\id="planner-media-layer"
    \\segment="planner-media-segment"
    \\sound="planner-long-six"
    \\
;

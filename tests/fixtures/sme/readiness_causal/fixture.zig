//! Restricted authored readiness fixture. Every owner compiles and loads the
//! source project, opens real files, decodes genuine Opus and runs the real
//! Planner. No decoded PCM, prepared command or original plan enters setup.
const std = @import("std");
pub const audio = @import("bugu_audio");
pub const rt = audio.runtime;
pub const music = audio.music;
pub const streaming = rt.streaming;
pub const planner = @import("sme-planner");
pub const continuous_spool = @import("sme-capture-file-spool");
const authored = @import("sme-early-bank-fixture");
const compiler = @import("sme-compiler");
const media = @import("sme-media-pipeline");
const bank = @import("sme-bank");
const t = std.testing;
pub const a = t.allocator;
pub const quantum: u32 = 32;
pub const prelude_frames: u64 = 256;
pub const final_frame: u64 = 1024;
pub const samples = (final_frame - prelude_frames) * 2;
// The long test keeps both independently constructed owners alive through the
// two authored handoffs and another three physical PCM-ring rotations.
pub const multi_ring_final_frame: u64 = 26368;
pub const multi_ring_samples = (multi_ring_final_frame - prelude_frames) * 2;
pub const multi_ring_pcm_bytes = multi_ring_samples * @sizeOf(f32);
pub const source_state = authored.state_calm;
pub const target_state = authored.state_active;
pub const source_segment = authored.segment_calm;
pub const target_segment = authored.segment_active;
pub const source_count = 4;
pub const PreludeMeta = struct {
    bank_hash: [32]u8,
    profile_hash: [32]u8,
    frame: u64,
    call_sequence: u64,
    gate: u64,
    observation_sequence: u64,
    worker_dispatch: u64,
};
pub const PreludeAcceptance = struct {
    meta: PreludeMeta = undefined,
    events: [16]rt.stream_acceptance_witness.Event = undefined,
    count: usize = 0,
    terminal: rt.stream_acceptance_witness.Terminal = undefined,
};
pub const Setup = struct { read_delay_ns: i64 = 0, prelude_acceptance: ?*PreludeAcceptance = null };

fn replace(text: *[]u8, old: []const u8, new: []const u8) !void {
    if (std.mem.indexOf(u8, text.*, old) == null) return error.MissingAuthoredText;
    const changed = try std.mem.replaceOwned(u8, a, text.*, old, new);
    a.free(text.*);
    text.* = changed;
}
const Sources = struct {
    reads: usize = 0,
    fn read(raw: *anyopaque, allocator: std.mem.Allocator, _: compiler.SoundSource, limit: usize) media.Error![]u8 {
        const self: *Sources = @ptrCast(@alignCast(raw));
        const wav = @import("sme-planner-compiler-fixture").meter_wav;
        if (wav.len > limit) return error.ResourceLimitExceeded;
        self.reads += 1;
        return allocator.dupe(u8, wav);
    }
};
pub fn build() ![]u8 {
    return buildWithRejectFallback(false);
}
/// Exact four-state/four-stem authored input from the public CLI reproduction.
/// Kept separate so the original two-stem witness fixture is unchanged.
pub fn buildFourStemDirect() ![]u8 {
    return @import("four_stem.zig").build();
}
/// Clearly separate early-exit derivative; does not qualify the original 8 s cue.
pub fn buildFourStemDirectEarlyExit() ![]u8 {
    return @import("four_stem.zig").buildEarlyExit();
}
/// The public causal first slice explicitly excludes next-boundary fallback.
/// Preserve the existing fixture default; compile the opted-in authored source.
pub fn buildWithRejectFallback(reject_fallback: bool) ![]u8 {
    var text = try a.dupe(u8, authored.source);
    defer a.free(text);
    if (reject_fallback) try replace(&text, "fallback=\"next_boundary\"", "fallback=\"reject\"");
    try replace(&text, "\"transitions\",\"bus\"", "\"transitions\",\"bus\",\"streaming\"");
    try replace(&text, "storage=\"resident\"", "storage=\"streaming\"");
    try replace(&text, "storage=\"streaming\"\nlayers={first=4,count=1}", "storage=\"resident\"\nlayers={first=4,count=1}");
    // A short legal first exit is too soon for the unchanged 1024-frame
    // deadline margin. The next occurrence is forecast, never rendered.
    try replace(&text, "loop_end_tick=960", "loop_end_tick=38400");
    try replace(&text, "end_tick=960", "end_tick=38400");
    try replace(&text, "tick=960", "tick=128");
    try replace(&text, "sync=\"next_bar\"", "sync=\"authored_exit_cue\"");
    try replace(&text, "id=\"early-path-active\"\ntransition=\"early-to-active\"", "id=\"early-path-active\"\ntransition=\"early-to-active\"\nhandoff=\"hard_cut\"");
    try replace(&text, "id=\"early-path-calm\"\ntransition=\"early-to-calm\"", "id=\"early-path-calm\"\ntransition=\"early-to-calm\"\nhandoff=\"hard_cut\"");
    var sources: Sources = .{};
    var pipeline: media.Pipeline = .{ .resolver = .{ .context = &sources, .read = Sources.read } };
    var registry: compiler.Registry = .{};
    try registry.registerMediaProviderContext(pipeline.provider());
    try @import("sme-tempo").install(&registry);
    try @import("sme-selection-compiler").install(&registry);
    try @import("sme-transition-compiler").install(&registry);
    try @import("sme-bus-compiler").install(&registry);
    var result = try registry.buildSource(a, text);
    errdefer result.deinit();
    var loaded = try bank.MusicBank.load(a, result.bytes);
    defer loaded.deinit();
    try t.expectEqual(@as(usize, 5), sources.reads);
    try t.expectEqual(@as(u32, 512), loaded.tables.platforms[loaded.metadata.profile].planner_minimum_window_frames);
    for (loaded.tables.sounds[0..source_count]) |sound| {
        try t.expectEqual(bank.schema.Storage.streaming, sound.storage);
        try t.expectEqual(bank.schema.CodecKind.ogg_opus, loaded.tables.codecs[sound.codec].kind);
        try t.expectEqual(@as(u64, 192000), sound.frames);
    }
    for (loaded.tables.segments[0..2]) |segment| {
        try t.expectEqual(@as(u32, 2), segment.layers.count);
        try t.expectEqual(@as(u64, 192000), segment.loop_end);
    }
    for (loaded.tables.transition_paths) |path| {
        try t.expectEqual(bank.schema.none, path.fill);
        try t.expectEqual(.hard_cut, path.handoff);
    }
    a.free(result.report.storage_decisions);
    return result.bytes;
}

pub const Cleanup = struct { leases: u64, instances: u64, opens: usize, closes: usize };
pub const Fixture = struct {
    const Descriptor = struct { id: u64, hash: [32]u8, length: u64 };
    control: *rt.ControlRuntime,
    renderer: *rt.RuntimeRenderer,
    owner: *music.MusicRuntime,
    service: *streaming.Service,
    bank_ref: ?music.MusicBankRefV1 = null,
    temporary: std.testing.TmpDir,
    bank_hash: [32]u8,
    descriptors: [source_count]Descriptor,
    files: [source_count]?std.Io.File = @splat(null),
    opens: usize = 0,
    reads: usize = 0,
    closes: usize = 0,
    bytes_read: usize = 0,
    delayed_reads: usize = 0,
    read_delay_ns: i64,
    wrong_owner: bool = false,
    worker_jobs: usize = 0,
    worker_quiescence_calls: u64 = 0,
    // One genuine Worker identity from source preparation through close.
    worker_thread: ?std.Thread = null,
    worker_request: std.atomic.Value(u64) = .init(0),
    worker_complete: std.atomic.Value(u64) = .init(0),
    worker_stop: std.atomic.Value(bool) = .init(false),
    worker_result: bool = false,
    worker_error: ?anyerror = null,
    initial_sequence: u64 = 0,
    initial_gate: u64 = 0,
    initial_call: u64 = 0,

    pub fn create(setup: Setup) !*Fixture {
        const bytes = try build();
        defer a.free(bytes);
        var loaded = try bank.MusicBank.load(a, bytes);
        defer loaded.deinit();
        var cleanup_transferred = false;
        const self = try a.create(Fixture);
        errdefer if (!cleanup_transferred) a.destroy(self);
        const control = try rt.ControlRuntime.create(a);
        errdefer if (!cleanup_transferred) a.destroy(control);
        const renderer = try a.create(rt.RuntimeRenderer);
        errdefer if (!cleanup_transferred) a.destroy(renderer);
        renderer.initInPlace(control, 48000);
        const owner = try music.MusicRuntime.createV1(a, control, renderer, .{ .kind = .offline, .control_driver = .integrated, .quantum_frames = quantum, .streaming_reservation = .release_profile, .seed = 26261021 });
        self.* = .{ .control = control, .renderer = renderer, .owner = owner, .service = owner.owned_streaming.?, .temporary = std.testing.tmpDir(.{}), .bank_hash = loaded.content_hash, .descriptors = undefined, .read_delay_ns = setup.read_delay_ns };
        // Subsequent errors use the ordinary bounded shutdown/Worker/Render
        // drain while the provider and its file handles remain alive.
        cleanup_transferred = true;
        errdefer _ = self.finish() catch unreachable;
        self.worker_thread = try std.Thread.spawn(.{}, workerMain, .{self});
        for (loaded.tables.sounds[0..source_count], 0..) |sound, i| {
            var path: [32]u8 = undefined;
            try self.temporary.dir.writeFile(t.io, .{ .sub_path = try std.fmt.bufPrint(&path, "{d}.opus", .{i}), .data = loaded.tables.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)] });
            self.descriptors[i] = .{ .id = sound.key.id, .hash = sound.audio_hash, .length = sound.blob_length };
        }
        const ticket = try owner.loadBankWithSources(bytes, .{ .context = self, .open = open, .read_at = read, .close = close });
        var status = try owner.pollLoad(ticket);
        for (0..8) |_| {
            if (status != .pending) break;
            _ = try self.workerOne();
            status = try owner.pollLoad(ticket);
        }
        if (status != .ready) return error.LoadDidNotComplete;
        self.bank_ref = status.ready.bank;
        try owner.acknowledgeLoad(ticket);
        try t.expectEqual(@as(usize, source_count), self.opens);
        _ = try owner.start(self.bank_ref.?, source_state);
        try self.pump();
        // Every refill is a genuine Worker completion and real acceptance.
        // Render is excluded throughout source setup and receipt collection.
        for (0..8) |_| {
            try self.workerDrain();
            try self.pump();
        }
        for (self.service.slots) |*slot| if (slot.occupied) {
            try t.expect(slot.pcm_ring.produced.load(.acquire) - slot.pcm_ring.control_consumed.load(.acquire) >= self.service.profile.high_frames);
        };
        var pcm: [quantum * 2]f32 = undefined;
        var nonzero = false;
        for (0..prelude_frames / quantum) |_| {
            self.renderer.render(&pcm, quantum, 2);
            for (pcm) |value| nonzero = nonzero or value != 0;
        }
        try self.pump();
        // The post-prelude high-water top-up is genuine carry-in work for the
        // next Render call. A long trial may retain its actual acceptance
        // evidence; legacy fixtures keep exactly their original attachment path.
        const prelude_bridge = if (setup.prelude_acceptance != null) try a.create(rt.stream_acceptance_witness.Bridge) else null;
        defer if (prelude_bridge) |bridge| a.destroy(bridge);
        var prelude_session: ?rt.stream_acceptance_witness.Session = null;
        if (prelude_bridge) |bridge| {
            bridge.* = .{};
            setup.prelude_acceptance.?.* = .{};
            prelude_session = try control.attachStreamAcceptanceWitness(bridge, 26261020);
        }
        var prelude_attached = prelude_session != null;
        defer if (prelude_attached) {
            control.closeStreamAcceptanceWitness(prelude_session.?) catch unreachable;
            while ((prelude_bridge.?.pop(prelude_session.?) catch unreachable) != null) {}
            control.detachStreamAcceptanceWitness(prelude_session.?) catch unreachable;
        };
        for (0..2) |_| {
            try self.workerDrain();
            try self.pump();
            if (prelude_session) |session| {
                const evidence = setup.prelude_acceptance.?;
                while (try prelude_bridge.?.pop(session)) |event| {
                    if (evidence.count == evidence.events.len) return error.PreludeEvidenceCapacity;
                    evidence.events[evidence.count] = event;
                    evidence.count += 1;
                }
            }
        }
        if (prelude_session) |session| {
            try control.closeStreamAcceptanceWitness(session);
            setup.prelude_acceptance.?.terminal = (try prelude_bridge.?.terminal(session)).?;
            setup.prelude_acceptance.?.meta = .{ .bank_hash = self.bank_hash, .profile_hash = self.service.profile.hash(), .frame = renderer.renderFrame(), .call_sequence = renderer.callObservation().sequence, .gate = control.scheduled.gate_number, .observation_sequence = self.service.observation_sequence.load(.acquire), .worker_dispatch = self.worker_request.load(.acquire) };
            try control.detachStreamAcceptanceWitness(session);
            prelude_attached = false;
        }
        try t.expect(nonzero);
        try t.expectEqual(source_state, (try owner.snapshotV1()).committed_state);
        while (try owner.pollReceiptV1() != null) {}
        while (try owner.pollPhaseReceiptV1() != null) {}
        try t.expect(owner.pending == null and owner.preparing == null);
        try t.expect(!self.service.replay_mode and self.service.clock != null);
        try t.expect(self.service.throughput.frames_per_second != null);
        for (self.service.slots) |*slot| if (slot.occupied) {
            try t.expect(slot.pending_job == null);
            const available = slot.pcm_ring.produced.load(.acquire) - slot.pcm_ring.control_consumed.load(.acquire);
            try t.expect(available >= self.service.profile.high_frames - prelude_frames);
        };
        self.initial_sequence = self.service.observation_sequence.load(.acquire);
        self.initial_gate = control.scheduled.gate_number;
        self.initial_call = renderer.callObservation().sequence;
        return self;
    }
    fn workerOnly(self: *Fixture) music.MusicSourceProviderV1.Error!void {
        if (!self.owner.worker_guard.load(.acquire)) {
            self.wrong_owner = true;
            return error.SourceReadFailed;
        }
    }
    fn open(raw: *anyopaque, request: music.MusicSourceProviderV1.Request) music.MusicSourceProviderV1.Error!music.MusicSourceProviderV1.Opened {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        for (self.descriptors, 0..) |desc, i| if (desc.id == request.sound_id) {
            if (self.files[i] != null or request.asset_generation != authored.generation or request.encoded_bytes != desc.length or !std.mem.eql(u8, &request.bank_hash, &self.bank_hash) or !std.mem.eql(u8, &request.encoded_hash, &desc.hash)) return error.InvalidSource;
            var path: [32]u8 = undefined;
            const name = std.fmt.bufPrint(&path, "{d}.opus", .{i}) catch return error.InvalidSource;
            self.files[i] = self.temporary.dir.openFile(t.io, name, .{}) catch return error.SourceUnavailable;
            self.opens += 1;
            return .{ .token = i + 1, .encoded_bytes = desc.length };
        };
        return error.SourceUnavailable;
    }
    fn read(raw: *anyopaque, token: u64, offset: u64, output: []u8) music.MusicSourceProviderV1.Error!void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        if (token == 0 or token > source_count) return error.InvalidSource;
        const file = self.files[@intCast(token - 1)] orelse return error.InvalidSource;
        self.reads += 1;
        self.bytes_read += output.len;
        if (self.read_delay_ns > 0) {
            std.Io.sleep(t.io, .fromNanoseconds(self.read_delay_ns), .awake) catch return error.SourceReadFailed;
            self.delayed_reads += 1;
        }
        if ((file.readPositionalAll(t.io, output, offset) catch return error.SourceReadFailed) != output.len) return error.SourceReadFailed;
    }
    fn close(raw: *anyopaque, token: u64) music.MusicSourceProviderV1.Error!void {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        if (token == 0 or token > source_count) return error.InvalidSource;
        const slot = &self.files[@intCast(token - 1)];
        const file = slot.* orelse return error.InvalidSource;
        file.close(t.io);
        slot.* = null;
        self.closes += 1;
    }
    pub fn pump(self: *Fixture) !void {
        _ = try self.control.controlTickV1(rt.max_control_drain);
    }
    fn workerMain(self: *Fixture) void {
        while (!self.worker_stop.load(.acquire)) {
            const requested = self.worker_request.load(.acquire);
            if (requested == self.worker_complete.load(.monotonic)) {
                std.atomic.spinLoopHint();
                continue;
            }
            self.worker_error = null;
            self.worker_result = self.owner.workerOneV1() catch |err| blk: {
                self.worker_error = err;
                break :blk false;
            };
            self.worker_complete.store(requested, .release);
        }
    }
    /// Dispatch and wait are separate so Control can make genuine acquisitions
    /// while the same persistent Worker is held at a production test barrier.
    /// A dispatch token is local harness coordination, never a replayed job ID.
    pub fn workerDispatch(self: *Fixture) !u64 {
        if (self.worker_thread == null) return error.FixtureWorkerStopped;
        const number = self.worker_request.load(.monotonic) + 1;
        if (number - 1 != self.worker_complete.load(.acquire)) return error.ConcurrentFixtureWorker;
        self.worker_request.store(number, .release);
        return number;
    }
    pub fn workerWait(self: *Fixture, number: u64) !bool {
        if (number == 0 or number != self.worker_request.load(.acquire)) return error.InvalidFixtureDispatch;
        const begin = std.Io.Clock.awake.now(t.io);
        while (self.worker_complete.load(.acquire) != number) {
            if (begin.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 5 * std.time.ns_per_s) return error.FixtureWorkerTimeout;
            std.atomic.spinLoopHint();
        }
        if (self.worker_error) |err| return err;
        return self.worker_result;
    }
    pub fn workerQuiescent(self: *Fixture) !void {
        self.worker_quiescence_calls = try std.math.add(u64, self.worker_quiescence_calls, 1);
        const requested = self.worker_request.load(.acquire);
        if (requested != self.worker_complete.load(.acquire)) _ = try self.workerWait(requested);
        // Pending/completed jobs are intentionally preserved. Only the active
        // Worker invocation has to finish before an unobserved attachment gap.
        if (self.worker_request.load(.acquire) != self.worker_complete.load(.acquire)) return error.ConcurrentFixtureWorker;
    }
    /// Serialized test dispatcher only; the real Worker never changes thread.
    pub fn workerOne(self: *Fixture) !bool {
        if (self.worker_thread == null) return false;
        return self.workerWait(try self.workerDispatch());
    }
    pub fn workerDrain(self: *Fixture) !void {
        for (0..streaming.release_profile.job_capacity + 1) |_| {
            if (!try self.workerOne()) return;
            self.worker_jobs += 1;
        }
        return error.WorkerQueueDidNotDrain;
    }
    pub fn finish(self: *Fixture) !Cleanup {
        self.read_delay_ns = 0;
        self.service.test_worker_hook = null;
        self.service.test_worker_stage_hook = null;
        self.service.test_acceptance_hook = null;
        self.service.test_publication_hook = null;
        self.service.test_readiness_hook = null;
        self.service.test_frontier_hook = null;
        self.control.scheduled.test_hook = null;
        self.control.scheduled.test_publication_hook = null;
        self.control.test_control_frontier_hook = null;
        self.control.test_before_collection_hook = null;
        self.owner.test_tick_hook = null;
        self.owner.test_collect_hook = null;
        self.renderer.test_group_release_hook = null;
        try self.owner.shutdown();
        var pcm: [quantum * 2]f32 = undefined;
        for (0..streaming.release_profile.max_streams + 16) |_| {
            try self.pump();
            try self.workerDrain();
            self.renderer.render(&pcm, quantum, 2);
            try self.pump();
            const report = self.owner.destroyQuiescent() catch |err| switch (err) {
                error.DrainPending => continue,
                else => return err,
            };
            self.worker_stop.store(true, .release);
            if (self.worker_thread) |worker| worker.join();
            self.worker_thread = null;
            const cleanup: Cleanup = .{ .leases = report.sample_leases, .instances = report.live_instances, .opens = self.opens, .closes = self.closes };
            try t.expectEqual(@as(u64, 0), cleanup.leases);
            try t.expectEqual(@as(u64, 0), cleanup.instances);
            try t.expectEqual(cleanup.opens, cleanup.closes);
            try t.expect(!self.wrong_owner);
            for (self.files) |file| try t.expect(file == null);
            self.temporary.cleanup();
            a.destroy(self.renderer);
            a.destroy(self.control);
            a.destroy(self);
            return cleanup;
        }
        return error.DrainPending;
    }
};

//! Standalone authored DIRECT crossfade fixture. The caller supplies the public
//! ConfigV1 that explicitly binds transition_id to the requested supported curve.
//! Nothing here changes the default curve or another fixture's source text.
//! Four original WAVs pass through the normal compiler and real file-backed
//! Opus Worker path. Expected PCM comes from separate full-file decoders and
//! scalar arithmetic, never Runtime's ramps, routing matrix or readiness facts.
const std = @import("std");
pub const runtime = @import("sme-runtime-v1-fixture");
pub const audio = runtime.audio;
pub const music = audio.music;
pub const rt = audio.runtime;
pub const source = runtime.source;
pub const bank = @import("sme-bank");
const opus = @import("sme-opus");
pub const a = std.testing.allocator;
const t = std.testing;
pub const Run = runtime.Run;
pub const source_count: usize = 4;
pub const Curve = @FieldType(std.meta.Child(@FieldType(@FieldType(music.MusicRuntimeConfigV1, "crossfade"), "bindings")), "curve");
pub const state_source = source.state_calm;
pub const state_target = source.state_active;
pub const segment_source = source.segment_calm;
pub const segment_target = source.segment_active;
pub const transition_id = bank.schema.music.hashName("early-to-active") catch unreachable;
pub const source_layer_ids = [_]u64{
    bank.schema.music.hashName("public-calm-0") catch unreachable,
    bank.schema.music.hashName("public-calm-1") catch unreachable,
    bank.schema.music.hashName("public-calm-2") catch unreachable,
    bank.schema.music.hashName("public-calm-3") catch unreachable,
};
pub const target_layer_ids = [_]u64{
    bank.schema.music.hashName("public-active-0") catch unreachable,
    bank.schema.music.hashName("public-active-1") catch unreachable,
    bank.schema.music.hashName("public-active-2") catch unreachable,
    bank.schema.music.hashName("public-active-3") catch unreachable,
};
pub const frames_per_tick: u64 = 5;
pub const exit_frame: u64 = 3840;
pub const fade_frames: u64 = 640;
pub const loop_frames: u64 = source.segment_frames;
pub const default_config: music.MusicRuntimeConfigV1 = .{
    .kind = .offline,
    .control_driver = .integrated,
    .quantum_frames = 32,
};

pub const Options = struct {
    /// Host-only explicit selection; never an authored bank-wire field.
    curve: Curve = .linear,
    /// Keep the required unused empty fill on the reverse route, so the crossing
    /// source exit belongs exclusively to the explicit DIRECT path.
    direct_only: bool = false,
    source_exit_tick: u64 = 768,
    fade_ticks: u64 = 128,
    tail_frames: u32 = 640,
    overlap_frames: u32 = 640,
    target_entry_tick: u64 = 0,
    loop_start_tick: u64 = 0,
    loop_end_tick: u64 = 960,
    meter_denominator: u16 = 4,
    handoff: bank.schema.Handoff = .continuous,

    pub fn sourceExitFrame(self: Options) !u64 {
        return std.math.mul(u64, self.source_exit_tick, frames_per_tick);
    }
    pub fn fadeFrames(self: Options) !u64 {
        return std.math.mul(u64, self.fade_ticks, frames_per_tick);
    }
    pub fn loopStartFrame(self: Options) !u64 {
        return std.math.mul(u64, self.loop_start_tick, frames_per_tick);
    }
    pub fn loopFrames(self: Options) !u64 {
        return std.math.mul(u64, self.loop_end_tick, frames_per_tick);
    }
    pub fn targetEntryFrame(self: Options) !u64 {
        return std.math.mul(u64, self.target_entry_tick, frames_per_tick);
    }
};
/// Source samples 3840..4799, then retirement exactly at the loop boundary.
pub const exact_loop_end: Options = .{ .fade_ticks = 192, .tail_frames = 960, .overlap_frames = 960 };
/// Historical compiler-negative geometry, admitted only by the explicit bounded
/// DIRECT one-loop extension. The four 4800-frame assets retain a 2400-frame
/// 1/8-meter loop; its 1920..2559 logical tail crosses one authored seam.
pub const crosses_loop_end: Options = .{ .source_exit_tick = 384, .loop_end_tick = 480, .meter_denominator = 8 };

fn replace(text: *[]u8, old: []const u8, new: []const u8) !void {
    if (std.mem.indexOf(u8, text.*, old) == null) return error.MissingAuthoredText;
    const changed = try std.mem.replaceOwned(u8, a, text.*, old, new);
    a.free(text.*);
    text.* = changed;
}

/// Caller owns the authored TOML, before normal compiler production.
pub fn sourceText(options: Options) ![]u8 {
    var text = try a.dupe(u8, source.source);
    defer a.free(text);
    try replace(&text, "\"transitions\",\"bus\"", "\"transitions\",\"bus\",\"streaming\"");
    if (options.direct_only) try replace(&text,
        "id=\"early-unused-zero-step\"\nsource_exit=\"early-calm-exit\"\ntarget_entry=\"early-active-entry\"",
        "id=\"early-unused-zero-step\"\nsource_exit=\"early-active-exit\"\ntarget_entry=\"early-calm-entry\"",
    );
    try replace(&text, "layers={first=0,count=2}", "layers={first=0,count=4}");
    try replace(&text, "layers={first=2,count=2}", "layers={first=4,count=4}");
    try replace(&text, "layers={first=4,count=1}", "layers={first=8,count=1}");
    try replace(&text, "storage=\"resident\"", "storage=\"streaming\"");
    try replace(&text, "storage=\"streaming\"\nlayers={first=8,count=1}", "storage=\"resident\"\nlayers={first=8,count=1}");

    const loops = try std.fmt.allocPrint(a, "loop_end={d}\nlayers={{first=", .{try options.loopFrames()});
    defer a.free(loops);
    try replace(&text, "layers={first=", loops);
    if (options.loop_start_tick != 0) {
        const start = try std.fmt.allocPrint(a, "loop_start={d}\nloop_end=", .{try options.loopStartFrame()});
        defer a.free(start);
        try replace(&text, "loop_end=", start);
        const start_tick = try std.fmt.allocPrint(a, "loop_start_tick={d}", .{options.loop_start_tick});
        defer a.free(start_tick);
        try replace(&text, "loop_start_tick=0", start_tick);
    }
    const loop_tick = try std.fmt.allocPrint(a, "loop_end_tick={d}", .{options.loop_end_tick});
    defer a.free(loop_tick);
    try replace(&text, "loop_end_tick=960", loop_tick);
    const meter = try std.fmt.allocPrint(a, "denominator={d}", .{options.meter_denominator});
    defer a.free(meter);
    try replace(&text, "denominator=4", meter);

    const exit = try std.fmt.allocPrint(a, "id=\"early-calm-exit\"\nsegment=\"early-calm-segment\"\nkind=\"exit\"\ntick={d}\ntail_frames={d}", .{ options.source_exit_tick, options.tail_frames });
    defer a.free(exit);
    try replace(&text, "id=\"early-calm-exit\"\nsegment=\"early-calm-segment\"\nkind=\"exit\"\ntick=960", exit);
    const reverse_exit = try std.fmt.allocPrint(a, "id=\"early-active-exit\"\nsegment=\"early-active-segment\"\nkind=\"exit\"\ntick={d}", .{options.loop_end_tick});
    defer a.free(reverse_exit);
    try replace(&text, "id=\"early-active-exit\"\nsegment=\"early-active-segment\"\nkind=\"exit\"\ntick=960", reverse_exit);
    const entry = try std.fmt.allocPrint(a, "id=\"early-active-entry\"\nsegment=\"early-active-segment\"\nkind=\"entry\"\ntick={d}", .{options.target_entry_tick});
    defer a.free(entry);
    try replace(&text, "id=\"early-active-entry\"\nsegment=\"early-active-segment\"\nkind=\"entry\"\ntick=0", entry);
    const transition = try std.fmt.allocPrint(a, "id=\"early-to-active\"\nfade_ticks={d}\noverlap_frames={d}\nfrom=", .{ options.fade_ticks, options.overlap_frames });
    defer a.free(transition);
    try replace(&text, "id=\"early-to-active\"\nfrom=", transition);
    try replace(&text, "sync=\"next_bar\"", "sync=\"authored_exit_cue\"");
    try replace(&text, "fallback=\"next_boundary\"", "fallback=\"reject\"");
    const path = try std.fmt.allocPrint(a, "id=\"early-path-active\"\nhandoff=\"{s}\"\ntransition=", .{@tagName(options.handoff)});
    defer a.free(path);
    try replace(&text, "id=\"early-path-active\"\ntransition=", path);

    const first = std.mem.indexOf(u8, text, "[[layers]]") orelse return error.MissingAuthoredText;
    const end = std.mem.indexOf(u8, text, "[[cues]]") orelse return error.MissingAuthoredText;
    var layers: std.Io.Writer.Allocating = .init(a);
    defer layers.deinit();
    const sounds = [_][]const u8{ "early-calm-a", "early-calm-b", "early-active-a", "early-active-b" };
    for ([_][]const u8{ "calm", "active" }) |segment| for (sounds, 0..) |sound, i| {
        try layers.writer.print("[[layers]]\nid=\"public-{s}-{d}\"\nsegment=\"early-{s}-segment\"\nsound=\"{s}\"\nbus=\"early-mono\"\n", .{ segment, i, segment, sound });
    };
    try layers.writer.writeAll("[[layers]]\nid=\"early-sfx-layer\"\nsegment=\"early-sfx-asset\"\nsound=\"early-sfx\"\nbus=\"early-mono\"\n");
    return std.mem.concat(a, u8, &.{ text[0..first], layers.written(), text[end..] });
}

pub fn build(options: Options) ![]u8 {
    const authored = try sourceText(options);
    defer a.free(authored);
    const bytes = try source.buildSource(a, authored);
    errdefer a.free(bytes);
    var loaded = try bank.MusicBank.load(a, bytes);
    defer loaded.deinit();
    for (loaded.tables.segments[0..2]) |segment| {
        try t.expectEqual(bank.schema.Storage.streaming, segment.storage);
        try t.expectEqual(@as(u32, source_count), segment.layers.count);
        try t.expectEqual(loop_frames, segment.frames);
        try t.expectEqual(try options.loopStartFrame(), segment.loop_start);
        try t.expectEqual(try options.loopFrames(), segment.loop_end);
    }
    for (loaded.tables.sounds[0..source_count]) |sound| {
        try t.expectEqual(bank.schema.Storage.streaming, sound.storage);
        try t.expectEqual(bank.schema.CodecKind.ogg_opus, loaded.tables.codecs[sound.codec].kind);
        try t.expectEqual(loop_frames, sound.frames);
        try t.expect(sound.chunks.count != 0 and sound.seeks.count != 0);
    }
    try t.expectEqual(bank.schema.Storage.resident, loaded.tables.sounds[source_count].storage);
    const rule = loaded.tables.transitions[0];
    try t.expectEqual(transition_id, rule.key.id);
    try t.expectEqual(options.fade_ticks, rule.fade_ticks);
    try t.expectEqual(options.overlap_frames, rule.overlap_frames);
    try t.expectEqual(bank.schema.none, rule.fill);
    const selected = loaded.tables.transition_paths[rule.paths.first];
    try t.expectEqual(bank.schema.none, selected.fill);
    try t.expectEqual(options.handoff, selected.handoff);
    try t.expectEqual(try options.sourceExitFrame(), loaded.tables.cues[selected.source_exit].frame);
    try t.expectEqual(options.tail_frames, loaded.tables.cues[selected.source_exit].tail_frames);
    try t.expectEqual(try options.targetEntryFrame(), loaded.tables.cues[selected.target_entry].frame);
    return bytes;
}

pub const ReadSelection = struct { request_id: u64, layer_id: ?u64 = null, min_ordinal: u64 = 0 };
pub const ReadBarrier = struct {
    selection: ReadSelection,
    entered: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
};
/// Pause a genuinely selected decode job, including jobs served from the
/// decoder's packet cache. This is not a synthetic provider read or completion.
pub const JobBarrier = struct {
    job_id: u64,
    entered: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),
    fn hook(raw: *anyopaque, job_id: u64) void {
        const self: *JobBarrier = @ptrCast(@alignCast(raw));
        if (job_id != self.job_id) return;
        if (!self.entered.swap(true, .acq_rel)) while (!self.release.load(.acquire)) std.atomic.spinLoopHint();
    }
};
const PersistentWorker = struct {
    const State = enum(u8) { idle, requested, running, done, stopping };
    owner: *music.MusicRuntime,
    thread: std.Thread = undefined,
    state: std.atomic.Value(State) = .init(.idle),
    result: bool = false,
    failure: ?anyerror = null,
    fn create(owner: *music.MusicRuntime) !*PersistentWorker {
        const self = try a.create(PersistentWorker);
        errdefer a.destroy(self);
        self.* = .{ .owner = owner };
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }
    fn run(self: *PersistentWorker) void {
        while (true) switch (self.state.load(.acquire)) {
            .stopping => return,
            .requested => {
                self.state.store(.running, .release);
                self.result = self.owner.workerOneV1() catch |err| failure: {
                    self.failure = err;
                    break :failure false;
                };
                self.state.store(.done, .release);
            },
            else => std.atomic.spinLoopHint(),
        };
    }
    fn begin(self: *PersistentWorker) void {
        std.debug.assert(self.state.load(.acquire) == .idle);
        self.failure = null;
        self.state.store(.requested, .release);
    }
    fn finish(self: *PersistentWorker) !bool {
        while (self.state.load(.acquire) != .done) std.atomic.spinLoopHint();
        const result = self.result;
        const failure = self.failure;
        self.state.store(.idle, .release);
        if (failure) |err| return err;
        return result;
    }
    fn one(self: *PersistentWorker) !bool {
        self.begin();
        return self.finish();
    }
    fn destroy(self: *PersistentWorker) void {
        std.debug.assert(self.state.load(.acquire) == .idle);
        self.state.store(.stopping, .release);
        self.thread.join();
        a.destroy(self);
    }
};

pub const Files = struct {
    const Descriptor = struct { id: u64, hash: [32]u8, length: u64 };
    options: Options,
    temporary: std.testing.TmpDir,
    bytes: []u8,
    bank_hash: [32]u8,
    descriptors: [source_count]Descriptor,
    files: [source_count]?std.Io.File = @splat(null),
    run: *Run,
    worker: ?*PersistentWorker = null,
    read_barrier: ?*ReadBarrier = null,
    job_barrier: ?*JobBarrier = null,
    read_failure: ?ReadSelection = null,
    reads: usize = 0,
    opens: usize = 0,
    closes: usize = 0,
    open_attempts: usize = 0,
    close_attempts: usize = 0,
    fail_open_call: ?usize = null,
    fail_close_once: bool = false,
    fail_read: bool = false,
    failed_reads: usize = 0,
    wrong_owner: bool = false,

    /// Creates an unloaded owner. Call load(), or drive loadBankWithSources
    /// explicitly when the test expects a capability/admission rejection.
    pub fn create(options: Options, config: music.MusicRuntimeConfigV1) !*Files {
        return createWithOwnerAllocator(options, config, a);
    }
    pub fn createWithOwnerAllocator(options: Options, config: music.MusicRuntimeConfigV1, owner_allocator: std.mem.Allocator) !*Files {
        return createOwnedBytes(options, try build(options), config, owner_allocator);
    }
    /// Copy caller-owned compiled bytes; Files owns only its copy on success.
    /// Every failure frees the copy, including failed owner construction.
    pub fn createFromBytesWithOwnerAllocator(options: Options, compiled: []const u8, config: music.MusicRuntimeConfigV1, owner_allocator: std.mem.Allocator) !*Files {
        return createOwnedBytes(options, try a.dupe(u8, compiled), config, owner_allocator);
    }
    fn createOwnedBytes(options: Options, bytes: []u8, config: music.MusicRuntimeConfigV1, owner_allocator: std.mem.Allocator) !*Files {
        errdefer a.free(bytes);
        var loaded = try bank.MusicBank.load(a, bytes);
        defer loaded.deinit();
        var temporary = std.testing.tmpDir(.{});
        errdefer temporary.cleanup();
        var descriptors: [source_count]Descriptor = undefined;
        for (loaded.tables.sounds[0..source_count], 0..) |sound, i| {
            var path: [32]u8 = undefined;
            try temporary.dir.writeFile(std.testing.io, .{ .sub_path = try std.fmt.bufPrint(&path, "{d}.opus", .{i}), .data = loaded.tables.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)] });
            descriptors[i] = .{ .id = sound.key.id, .hash = sound.audio_hash, .length = sound.blob_length };
        }
        const run = try Run.createWithOwnerAllocator(config, owner_allocator);
        errdefer run.finish() catch unreachable;
        const self = try a.create(Files);
        self.* = .{ .options = options, .temporary = temporary, .bytes = bytes, .bank_hash = loaded.content_hash, .descriptors = descriptors, .run = run };
        return self;
    }
    pub fn provider(self: *Files) music.MusicSourceProviderV1 {
        return .{ .context = self, .open = open, .read_at = read, .close = close };
    }
    fn workerOnly(self: *Files) music.MusicSourceProviderV1.Error!void {
        if (!self.run.owner.worker_guard.load(.acquire) or self.run.owner.control_guard.load(.acquire)) {
            self.wrong_owner = true;
            return error.SourceReadFailed;
        }
    }
    fn open(raw: *anyopaque, request: music.MusicSourceProviderV1.Request) music.MusicSourceProviderV1.Error!music.MusicSourceProviderV1.Opened {
        const self: *Files = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        self.open_attempts += 1;
        if (self.fail_open_call == self.open_attempts) return error.SourceUnavailable;
        for (self.descriptors, 0..) |desc, i| if (desc.id == request.sound_id) {
            if (self.files[i] != null or request.asset_generation != source.generation or request.encoded_bytes != desc.length or !std.mem.eql(u8, &request.bank_hash, &self.bank_hash) or !std.mem.eql(u8, &request.encoded_hash, &desc.hash)) return error.InvalidSource;
            var path: [32]u8 = undefined;
            const name = std.fmt.bufPrint(&path, "{d}.opus", .{i}) catch return error.InvalidSource;
            self.files[i] = self.temporary.dir.openFile(std.testing.io, name, .{}) catch return error.SourceUnavailable;
            self.opens += 1;
            return .{ .token = i + 1, .encoded_bytes = desc.length };
        };
        return error.SourceUnavailable;
    }
    fn selectedRead(self: *Files, selection: ReadSelection) bool {
        const service = self.run.owner.owned_streaming orelse return false;
        for (service.jobs) |job| {
            if (job.state.load(.acquire) != .running or job.descriptor.group != selection.request_id or job.ordinal < selection.min_ordinal) continue;
            if (selection.layer_id) |layer| if (job.descriptor.layer != layer) continue;
            return true;
        }
        return false;
    }
    fn read(raw: *anyopaque, token: u64, offset: u64, destination: []u8) music.MusicSourceProviderV1.Error!void {
        const self: *Files = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        if (token == 0 or token > source_count) return error.InvalidSource;
        const index: usize = @intCast(token - 1);
        const file = self.files[index] orelse return error.InvalidSource;
        const length = self.descriptors[index].length;
        if (offset > length or destination.len > length - offset) return error.InvalidSource;
        self.reads += 1;
        if (self.read_barrier) |barrier| if (self.selectedRead(barrier.selection)) {
            if (!barrier.entered.swap(true, .acq_rel)) while (!barrier.release.load(.acquire)) std.atomic.spinLoopHint();
        };
        if (self.fail_read or (if (self.read_failure) |selection| self.selectedRead(selection) else false)) {
            self.failed_reads += 1;
            return error.SourceReadFailed;
        }
        const count = file.readPositionalAll(std.testing.io, destination, offset) catch return error.SourceReadFailed;
        if (count != destination.len) return error.SourceReadFailed;
    }
    fn close(raw: *anyopaque, token: u64) music.MusicSourceProviderV1.Error!void {
        const self: *Files = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        self.close_attempts += 1;
        if (self.fail_close_once) {
            self.fail_close_once = false;
            return error.SourceCloseFailed;
        }
        if (token == 0 or token > source_count) return error.InvalidSource;
        const slot = &self.files[@intCast(token - 1)];
        const file = slot.* orelse return error.InvalidSource;
        file.close(std.testing.io);
        slot.* = null;
        self.closes += 1;
    }
    pub fn enableWorkerThread(self: *Files) !void {
        if (self.worker != null) return error.InvalidFixtureState;
        self.worker = try PersistentWorker.create(self.run.owner);
    }
    pub fn workerOne(self: *Files) !bool {
        if (self.worker) |worker| return worker.one();
        return self.run.owner.workerOneV1();
    }
    pub fn workerDrain(self: *Files) !void {
        for (0..rt.streaming.release_profile.job_capacity + 1) |_| if (!try self.workerOne()) return;
        return error.WorkerQueueDidNotDrain;
    }
    pub fn blockRead(self: *Files, barrier: *ReadBarrier) !void {
        const worker = self.worker orelse return error.InvalidFixtureState;
        if (self.read_barrier != null or self.job_barrier != null) return error.InvalidFixtureState;
        self.read_barrier = barrier;
        errdefer self.read_barrier = null;
        for (0..rt.streaming.release_profile.job_capacity + 1) |_| {
            worker.begin();
            while (!barrier.entered.load(.acquire) and worker.state.load(.acquire) != .done) std.atomic.spinLoopHint();
            if (barrier.entered.load(.acquire)) return;
            _ = try worker.finish();
        }
        return error.MissingRealProviderRead;
    }
    pub fn releaseRead(self: *Files, barrier: *ReadBarrier) !void {
        if (self.read_barrier != barrier) return error.InvalidFixtureState;
        barrier.release.store(true, .release);
        defer self.read_barrier = null;
        _ = try self.worker.?.finish();
    }
    pub fn blockJob(self: *Files, barrier: *JobBarrier) !void {
        const worker = self.worker orelse return error.InvalidFixtureState;
        const service = self.run.owner.owned_streaming orelse return error.InvalidFixtureState;
        if (self.read_barrier != null or self.job_barrier != null or service.test_worker_hook != null) return error.InvalidFixtureState;
        self.job_barrier = barrier;
        service.test_worker_hook = .{ .context = barrier, .call = JobBarrier.hook };
        errdefer {
            self.job_barrier = null;
            service.test_worker_hook = null;
        }
        for (0..rt.streaming.release_profile.job_capacity + 1) |_| {
            worker.begin();
            while (!barrier.entered.load(.acquire) and worker.state.load(.acquire) != .done) std.atomic.spinLoopHint();
            if (barrier.entered.load(.acquire)) return;
            _ = try worker.finish();
        }
        return error.MissingRealWorkerJob;
    }
    pub fn releaseJob(self: *Files, barrier: *JobBarrier) !void {
        if (self.job_barrier != barrier) return error.InvalidFixtureState;
        barrier.release.store(true, .release);
        defer {
            self.run.owner.owned_streaming.?.test_worker_hook = null;
            self.job_barrier = null;
        }
        _ = try self.worker.?.finish();
    }
    pub fn load(self: *Files) !void {
        const ticket = try self.run.owner.loadBankWithSources(self.bytes, self.provider());
        try t.expect(try self.workerOne());
        var loaded = try self.run.owner.pollLoad(ticket);
        if (self.run.owner.config_v1.streaming_reservation == .release_profile) {
            try t.expect(loaded == .pending);
            try t.expectEqual(@as(usize, 0), self.opens);
            try t.expect(try self.workerOne());
            loaded = try self.run.owner.pollLoad(ticket);
        }
        try t.expect(loaded == .ready);
        self.run.bank = loaded.ready.bank;
        try self.run.owner.acknowledgeLoad(ticket);
        try t.expectEqual(source_count, self.opens);
        try t.expectEqual(@as(u32, 8192), self.run.owner.owned_streaming.?.profile.ring_frames);
    }
    pub fn render(self: *Files, frames: u32) ![]f32 {
        const reads = self.reads;
        const pcm = try self.run.render(frames);
        errdefer a.free(pcm);
        try t.expectEqual(reads, self.reads);
        try t.expect(!self.wrong_owner);
        return pcm;
    }
    pub fn step(self: *Files, frames: u32) !void {
        try self.workerDrain();
        try self.run.pump();
        a.free(try self.render(frames));
        try self.run.pump();
    }
    pub fn finish(self: *Files) !void {
        // A blocked real read must be released by the caller before cleanup;
        // never acknowledge it, clear its lease or reclaim its provider early.
        if (self.read_barrier != null) return error.WorkerReadStillBlocked;
        if (self.job_barrier != null) return error.WorkerJobStillBlocked;
        try self.run.owner.shutdown();
        for (0..rt.streaming.release_profile.max_streams + 8) |_| {
            try self.run.pump();
            try self.workerDrain();
            a.free(try self.render(256));
            try self.run.pump();
            const report = self.run.owner.destroyQuiescent() catch |err| switch (err) {
                error.DrainPending => continue,
                else => return err,
            };
            if (self.worker) |worker| worker.destroy();
            try t.expectEqual(@as(u64, 0), report.sample_leases);
            try t.expectEqual(@as(u64, 0), report.live_instances);
            try t.expectEqual(self.opens, self.closes);
            try t.expect(!self.wrong_owner);
            for (self.files) |file| try t.expect(file == null);
            a.destroy(self.run.renderer);
            a.destroy(self.run.control);
            a.destroy(self.run);
            self.temporary.cleanup();
            a.free(self.bytes);
            a.destroy(self);
            return;
        }
        return error.DrainPending;
    }
};

/// Independent expected timing. Supply the actual initial-entry receipt frame
/// and the authored/planned target frame; do not read observed group gains.
pub const EmergencyStop = struct { frame: u64, release_frames: u32 };
pub const Timeline = struct {
    curve: Curve = .linear,
    emergency_stop: ?EmergencyStop = null,
    source_start: u64,
    target_start: ?u64 = null,
    fade: u64 = fade_frames,
    source_loop: u64 = loop_frames,
    target_loop: u64 = loop_frames,
    target_entry: u64 = 0,
};
pub const PcmEvidence = struct {
    source_frames: usize = 0,
    overlap_frames: usize = 0,
    target_frames: usize = 0,
    first_overlap: usize = 0,
    last_overlap: usize = 0,
    first_full_target: usize = 0,
    nonzero_expected: usize = 0,
    emergency_frames: usize = 0,
    source_release_frames: usize = 0,
    target_release_frames: usize = 0,
    first_emergency: usize = 0,
    last_source_release: usize = 0,
    last_target_release: usize = 0,
    first_silent: usize = 0,

    pub fn add(self: *PcmEvidence, other: PcmEvidence) void {
        inline for (comptime std.meta.fieldNames(PcmEvidence)) |field| @field(self, field) += @field(other, field);
    }
};
pub const Oracle = struct {
    samples: [source_count][]f32,

    pub fn decode(bytes: []const u8) !Oracle {
        var loaded = try bank.MusicBank.load(a, bytes);
        defer loaded.deinit();
        var result: Oracle = .{ .samples = undefined };
        var completed: usize = 0;
        errdefer for (result.samples[0..completed]) |samples| a.free(samples);
        for (loaded.tables.sounds[0..source_count], 0..) |sound, i| {
            const encoded = loaded.tables.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)];
            var scan = try opus.inspect(a, encoded);
            defer scan.deinit();
            try t.expectEqual(@as(u8, 1), scan.info.channels);
            try t.expectEqual(sound.frames, scan.info.audible_frames);
            var decoder = try opus.Decoder.prepare(a, scan.info, opus.scanReader(&scan), scan.packets[2].byte_offset);
            defer decoder.deinit();
            result.samples[i] = try a.alloc(f32, @intCast(scan.info.audible_frames));
            completed += 1;
            const decoded = try decoder.decode(result.samples[i]);
            try t.expect(decoded.eos);
            try decoder.validatePayloadToEnd();
        }
        return result;
    }
    pub fn deinit(self: *Oracle) void {
        for (self.samples) |samples| a.free(samples);
        self.* = undefined;
    }
    pub fn sumAt(self: *const Oracle, cursor: u64) !f64 {
        var sum: f64 = 0;
        for (self.samples) |samples| {
            if (cursor >= samples.len) return error.InvalidOracleCursor;
            sum += @as(f64, samples[@intCast(cursor)]);
        }
        return sum;
    }
    const Gains = struct { source: f64, target: f64 };
    /// Independent analytic law. In particular this never calls the production
    /// equal-power kernel or reads a Render group gain/readiness observation.
    fn gains(curve: Curve, elapsed: u64, duration: u64) !Gains {
        if (duration == 0 or elapsed >= duration) return .{ .source = 0, .target = 1 };
        const progress = @as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(duration));
        return switch (curve) {
            .linear => .{ .source = 1 - progress, .target = progress },
            .equal_power => .{ .source = @cos(std.math.pi * progress / 2), .target = @sin(std.math.pi * progress / 2) },
            else => error.InvalidOracleCurve,
        };
    }
    fn sourceReleaseFrames(timeline: Timeline, stop: EmergencyStop) !u64 {
        const onset = timeline.target_start orelse return error.InvalidOracleTimeline;
        const natural_end = try std.math.add(u64, onset, timeline.fade);
        return @min(stop.release_frames, natural_end -| stop.frame);
    }
    /// Recreate existing capture-before-update f32 arithmetic after interruption.
    /// Its initial equal-power value comes from f64 trig above, not the LUT.
    fn linearRelease(initial: f32, duration: u64, elapsed: u64) f32 {
        if (duration == 0 or elapsed >= duration) return 0;
        const step = -initial / @as(f32, @floatFromInt(duration));
        var value = initial;
        for (0..@intCast(elapsed)) |_| value += step;
        return value;
    }
    fn emergencyGains(timeline: Timeline, stop: EmergencyStop, frame: u64) !Gains {
        const onset = timeline.target_start orelse return error.InvalidOracleTimeline;
        if (stop.frame <= onset or frame < stop.frame) return error.InvalidOracleTimeline;
        const prior = try gains(timeline.curve, stop.frame - onset, timeline.fade);
        const elapsed = frame - stop.frame;
        return .{
            .source = linearRelease(@floatCast(prior.source), try sourceReleaseFrames(timeline, stop), elapsed),
            .target = linearRelease(@floatCast(prior.target), stop.release_frames, elapsed),
        };
    }
    pub fn expected(self: *const Oracle, timeline: Timeline, frame: u64) !f32 {
        if (timeline.source_loop == 0 or timeline.target_loop == 0) return error.InvalidOracleTimeline;
        if (frame < timeline.source_start) return 0;
        const source_cursor = (frame - timeline.source_start) % timeline.source_loop;
        const center_to_stereo = @sqrt(@as(f64, 0.5));
        if (timeline.target_start) |start| if (frame >= start) {
            const elapsed = frame - start;
            const target_cursor = (try std.math.add(u64, timeline.target_entry, elapsed)) % timeline.target_loop;
            const weight = if (timeline.emergency_stop) |stop|
                (if (frame >= stop.frame) try emergencyGains(timeline, stop, frame) else try gains(timeline.curve, elapsed, timeline.fade))
            else
                try gains(timeline.curve, elapsed, timeline.fade);
            return @floatCast((weight.source * try self.sumAt(source_cursor) + weight.target * try self.sumAt(target_cursor)) * center_to_stereo);
        };
        return @floatCast(try self.sumAt(source_cursor) * center_to_stereo);
    }
    pub fn expectPcm(self: *const Oracle, timeline: Timeline, first_frame: u64, pcm: []const f32) !PcmEvidence {
        if (pcm.len % 2 != 0) return error.InvalidOraclePcm;
        var evidence: PcmEvidence = .{};
        for (0..pcm.len / 2) |offset| {
            const frame = try std.math.add(u64, first_frame, offset);
            const sample = try self.expected(timeline, frame);
            try t.expectApproxEqAbs(sample, pcm[offset * 2], 0.00002);
            try t.expectApproxEqAbs(sample, pcm[offset * 2 + 1], 0.00002);
            if (@abs(sample) > 0.0001) evidence.nonzero_expected += 1;
            if (frame < timeline.source_start) continue;
            if (timeline.emergency_stop) |stop| if (frame >= stop.frame) {
                const elapsed = frame - stop.frame;
                const source_release = try sourceReleaseFrames(timeline, stop);
                evidence.emergency_frames += 1;
                if (elapsed == 0) evidence.first_emergency += 1;
                if (elapsed < source_release) evidence.source_release_frames += 1;
                if (source_release != 0 and elapsed + 1 == source_release) evidence.last_source_release += 1;
                if (elapsed < stop.release_frames) evidence.target_release_frames += 1;
                if (elapsed + 1 == stop.release_frames) evidence.last_target_release += 1;
                if (elapsed == stop.release_frames) evidence.first_silent += 1;
                continue;
            };
            if (timeline.target_start) |start| if (frame >= start) {
                const elapsed = frame - start;
                if (elapsed < timeline.fade) {
                    evidence.overlap_frames += 1;
                    if (elapsed == 0) evidence.first_overlap += 1;
                    if (elapsed + 1 == timeline.fade) evidence.last_overlap += 1;
                } else {
                    evidence.target_frames += 1;
                    if (elapsed == timeline.fade) evidence.first_full_target += 1;
                }
                continue;
            };
            evidence.source_frames += 1;
        }
        return evidence;
    }
};

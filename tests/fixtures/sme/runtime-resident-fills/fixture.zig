//! Ordinary source/media/compiler bank fixture for resident fill integration.
//! Four real stems per music segment; authored gains make each phase audible
//! and distinguishable. All sources are the unchanged original CC0 mono WAV.
//! No completed bank, planner output, scheduler receipt or PCM is fabricated.
const std = @import("std");
const bank = @import("sme-bank");
const compiler = @import("sme-compiler");
const media = @import("sme-media-pipeline");
pub const runtime = @import("sme-runtime-v1-fixture");
pub const audio = runtime.audio;
pub const music = runtime.music;
pub const Run = runtime.Run;
pub const a = std.testing.allocator;
pub const project = @embedFile("project.toml");
pub const wav = @import("sme-media-pipeline-fixtures").mono;
pub const state_source = music.MusicStateId.fromName("source-state") catch unreachable;
pub const state_target = music.MusicStateId.fromName("target-state") catch unreachable;
pub const segments = [_]music.SegmentId{
    music.SegmentId.fromName("source") catch unreachable,
    music.SegmentId.fromName("fill-a") catch unreachable,
    music.SegmentId.fromName("fill-b") catch unreachable,
    music.SegmentId.fromName("target") catch unreachable,
};
pub const sound_sfx = bank.schema.music.hashName("sfx-stem") catch unreachable;
pub const bar_frames: u64 = 2400;
pub const start_frame: u64 = 128;
pub const music_stems: u16 = 4;
pub const gains_db = [_]f32{ -24, -18, -12, -6 };
pub const Driver = @FieldType(music.MusicRuntimeConfigV1, "control_driver");
pub const Sync = enum { next_bar, authored_exit_cue };
pub const Options = struct { fills: u2 = 2, sync: Sync = .next_bar, continue_after_a: bool = true, unrelated_stream: bool = false };

/// Changes only authoring text before the shared Registry parses it. The
/// default file is itself a complete two-fill project, with real continuation
/// paths from both intermediate segments to the same target state.
pub fn sourceText(allocator: std.mem.Allocator, options: Options) ![]u8 {
    if (options.fills > 2) return error.InvalidFixtureOptions;
    const replacement = switch (options.fills) {
        0 => "fill=\"zero-fills\"",
        1 => "fill=\"one-fill\"",
        2 => "fill=\"two-fills\"",
        else => unreachable,
    };
    var selected = try std.mem.replaceOwned(u8, allocator, project, "fill=\"two-fills\"", replacement);
    errdefer allocator.free(selected);
    if (options.sync == .authored_exit_cue) {
        const changed = try std.mem.replaceOwned(u8, allocator, selected, "sync=\"next_bar\"", "sync=\"authored_exit_cue\"");
        allocator.free(selected);
        selected = changed;
    }
    if (!options.continue_after_a) {
        const path =
            \\[[transition_paths]]
            \\id="continue-after-a"
            \\transition="to-target"
            \\source_exit="fill-a-exit"
            \\target_entry="target-entry"
            \\fill="remaining-b"
            \\handoff="hard_cut"
            \\
        ;
        const without_path = try std.mem.replaceOwned(u8, allocator, selected, path, "");
        allocator.free(selected);
        selected = without_path;
        const changed = try std.mem.replaceOwned(u8, allocator, selected, "paths={first=0,count=3}", "paths={first=0,count=2}");
        allocator.free(selected);
        selected = changed;
    }
    if (options.unrelated_stream) {
        const capabilities = try std.mem.replaceOwned(u8, allocator, selected, "\"transitions\",\"bus\"", "\"transitions\",\"bus\",\"streaming\"");
        allocator.free(selected);
        selected = capabilities;
        const extra =
            \\
            \\[[sounds]]
            \\id="unrelated-stream"
            \\source="mono.wav"
            \\[[segments]]
            \\id="unrelated-stream-asset"
            \\theme="theme"
            \\tempo="clock"
            \\storage="streaming"
            \\layers={first=17,count=1}
            \\cues={first=9,count=2}
            \\[[layers]]
            \\id="unrelated-stream-layer"
            \\segment="unrelated-stream-asset"
            \\sound="unrelated-stream"
            \\bus="mono-master"
            \\[[cues]]
            \\id="unrelated-stream-entry"
            \\segment="unrelated-stream-asset"
            \\kind="entry"
            \\tick=0
            \\[[cues]]
            \\id="unrelated-stream-exit"
            \\segment="unrelated-stream-asset"
            \\kind="exit"
            \\tick=480
            \\
        ;
        const appended = try std.mem.concat(allocator, u8, &.{ selected, extra });
        allocator.free(selected);
        selected = appended;
    }
    return selected;
}

/// A CLI test can preview this directory using its normal source resolver.
/// No special compiler hook is required: both ordinary source files are here.
pub fn writeProject(allocator: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, options: Options) !void {
    const text = try sourceText(allocator, options);
    defer allocator.free(text);
    try dir.writeFile(io, .{ .sub_path = "project.toml", .data = text });
    try dir.writeFile(io, .{ .sub_path = "mono.wav", .data = wav });
}

const Sources = struct {
    reads: usize = 0,
    fn read(raw: *anyopaque, allocator: std.mem.Allocator, input: compiler.SoundSource, limit: usize) media.Error![]u8 {
        const self: *Sources = @ptrCast(@alignCast(raw));
        if (!std.mem.eql(u8, input.path, "mono.wav")) return error.SourceReadFailed;
        if (wav.len > limit) return error.ResourceLimitExceeded;
        self.reads += 1;
        return allocator.dupe(u8, wav);
    }
};

pub fn build(allocator: std.mem.Allocator, options: Options) ![]u8 {
    const text = try sourceText(allocator, options);
    defer allocator.free(text);
    var sources: Sources = .{};
    var pipeline: media.Pipeline = .{ .resolver = .{ .context = &sources, .read = Sources.read } };
    var registry: compiler.Registry = .{};
    try registry.registerMediaProviderContext(pipeline.provider());
    try @import("sme-tempo").install(&registry);
    try @import("sme-selection-compiler").install(&registry);
    try @import("sme-transition-compiler").install(&registry);
    try @import("sme-bus-compiler").install(&registry);
    var result = try registry.buildSource(allocator, text);
    errdefer result.deinit();
    var loaded = try bank.MusicBank.load(allocator, result.bytes);
    defer loaded.deinit();
    const tables = loaded.tables;
    const path_count: usize = if (options.continue_after_a) 3 else 2;
    const extra: usize = @intFromBool(options.unrelated_stream);
    if (sources.reads != 2 + extra or tables.segments.len != 5 + extra or tables.layers.len != 17 + extra or tables.transition_paths.len != path_count or tables.fills.len != 4 or tables.fill_steps.len != 2) return error.InvalidFixtureMedia;
    for (tables.sounds[0..2]) |sound| {
        if (sound.storage != .resident or sound.frames != bar_frames or sound.layout != .mono or sound.channels != 1 or tables.codecs[sound.codec].kind != .pcm_f32le) return error.InvalidFixtureMedia;
    }
    for (tables.segments[0..4]) |segment| {
        if (segment.layers.count != music_stems or segment.frames != bar_frames or segment.loop_start != 0 or segment.loop_end != bar_frames) return error.InvalidFixtureMedia;
    }
    if (options.unrelated_stream) {
        const sound = tables.sounds[2];
        if (sound.storage != .streaming or sound.frames != bar_frames or sound.chunks.count == 0 or sound.seeks.count == 0) return error.InvalidFixtureMedia;
    }
    allocator.free(result.report.storage_decisions);
    return result.bytes;
}

pub fn create(options: Options, driver: Driver) !*Run {
    const bytes = try build(a, options);
    defer a.free(bytes);
    // Thirty-two divides every authored phase and test observation point, so
    // backend render-ahead cannot cross a boundary hidden by our PCM slicing.
    const run = try Run.create(.{ .kind = .offline, .control_driver = driver, .quantum_frames = 32 });
    errdefer run.finish() catch unreachable;
    const ticket = try run.owner.loadBank(bytes);
    try std.testing.expect(try run.owner.workerOneV1());
    const loaded = try run.owner.pollLoad(ticket);
    try std.testing.expect(loaded == .ready);
    run.bank = loaded.ready.bank;
    try run.owner.acknowledgeLoad(ticket);
    return run;
}

pub fn advance(run: *Run, frames: u32) !void {
    const pcm = try run.render(frames);
    a.free(pcm);
}
pub fn renderTo(run: *Run, end: u64) !void {
    const frame = run.renderer.renderFrame();
    if (end < frame or (end - frame) % 32 != 0) return error.InvalidFixtureFrame;
    if (end > frame) try advance(run, @intCast(end - frame));
}
pub fn clearReceipts(run: *Run) !void {
    while (try run.owner.pollReceiptV1() != null) {}
    while (try run.owner.pollPhaseReceiptV1() != null) {}
}
pub fn start(run: *Run) ![]f32 {
    _ = try run.owner.start(run.bank.?, state_source);
    try run.pump();
    const pcm = try run.render(256);
    errdefer a.free(pcm);
    try run.pump();
    try std.testing.expectEqual(state_source, (try run.owner.snapshotV1()).committed_state);
    try clearReceipts(run);
    return pcm;
}
pub fn startSfx(run: *Run) !audio.runtime.InstanceHandle {
    const lease = try run.owner.acquireSound(@enumFromInt(run.bank.?.asset_generation), sound_sfx);
    defer lease.release();
    const instance = try run.control.reserveInstance();
    try run.control.submitPlay(.{ .instance = instance, .owner = lease.owner, .params = .{ .loop = true, .bus = .sfx, .gain = 0.25, .lowpass_hz = 24000, .pan = -1 } });
    return instance;
}
pub const peak = runtime.peak;

/// The route is still fully resident and owns zero stream windows. This real
/// file-backed unrelated asset instantiates Service and exercises preparing
/// alias cleanup; it does not claim streaming-fill support.
pub const StreamingRun = struct {
    run: *Run,
    temporary: std.testing.TmpDir,
    self_allocator: std.mem.Allocator,
    init_probe: ?*InitProbe = null,
    read_attempts: usize = 0,
    bank_hash: [32]u8,
    sound_id: u64,
    encoded_hash: [32]u8,
    encoded_bytes: u64,
    file: ?std.Io.File = null,
    opens: usize = 0,
    reads: usize = 0,
    closes: usize = 0,
    wrong_owner: bool = false,

    pub const InitProbe = struct {
        run_created: bool = false,
        run_drained: bool = false,
        temporary_cleaned: bool = false,
        opens: usize = 0,
        read_attempts: usize = 0,
        closes: usize = 0,
        wrong_owner: bool = false,
        sample_leases: ?u64 = null,
        live_instances: ?u64 = null,
        load_failure: ?music.MusicRuntimeFailureV1 = null,
    };
    pub const InitOptions = struct {
        // Only the fixture wrapper allocation uses this allocator. Runtime and
        // compiler allocations retain their ordinary testing allocator.
        self_allocator: std.mem.Allocator = a,
        truncate_source: bool = false,
        probe: ?*InitProbe = null,
    };
    pub fn create(options: Options) !*StreamingRun {
        return createWithInit(options, .{});
    }
    pub fn createWithInit(options: Options, init_options: InitOptions) !*StreamingRun {
        var selected = options;
        selected.unrelated_stream = true;
        const bytes = try build(a, selected);
        // loadBankWithSources copies its input. No wrapper ownership transfer
        // is needed, including when initialization later unwinds.
        defer a.free(bytes);
        var loaded = try bank.MusicBank.load(a, bytes);
        defer loaded.deinit();
        const sound = loaded.tables.sounds[2];
        const self = resources: {
            const run = try Run.create(.{ .kind = .offline, .control_driver = .integrated, .quantum_frames = 32 });
            if (init_options.probe) |probe| probe.run_created = true;
            errdefer {
                run.finish() catch unreachable;
                if (init_options.probe) |probe| probe.run_drained = true;
            }
            const owned = try init_options.self_allocator.create(StreamingRun);
            owned.* = .{
                .run = run,
                .temporary = std.testing.tmpDir(.{}),
                .self_allocator = init_options.self_allocator,
                .init_probe = init_options.probe,
                .bank_hash = loaded.content_hash,
                .sound_id = sound.key.id,
                .encoded_hash = sound.audio_hash,
                .encoded_bytes = sound.blob_length,
            };
            break :resources owned;
        };
        // The block above ended its provisional Run guard. From this point the
        // complete wrapper is sole owner; its context and temp file survive
        // shutdown, actual Worker close and quiescent destruction on every error.
        errdefer self.finish() catch unreachable;
        const encoded = loaded.tables.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)];
        const file_bytes = if (init_options.truncate_source) encoded[0..1] else encoded;
        try self.temporary.dir.writeFile(std.testing.io, .{ .sub_path = "unrelated.opus", .data = file_bytes });
        const ticket = try self.run.owner.loadBankWithSources(bytes, .{ .context = self, .open = open, .read_at = read, .close = close });
        try std.testing.expect(try self.run.owner.workerOneV1());
        var result = try self.run.owner.pollLoad(ticket);
        // Failed source preparation remains pending until its actual Worker
        // close is acquired. Keep the provider context alive through rollback.
        for (0..4) |_| {
            if (result != .pending) break;
            _ = try self.run.owner.workerOneV1();
            result = try self.run.owner.pollLoad(ticket);
        }
        if (result == .failed) {
            if (init_options.probe) |probe| probe.load_failure = result.failed;
            return error.SourceInitializationFailed;
        }
        try std.testing.expect(result == .ready);
        self.run.bank = result.ready.bank;
        try self.run.owner.acknowledgeLoad(ticket);
        try std.testing.expect(self.run.owner.generation.?.service != null);
        try std.testing.expect(self.run.control.streaming_service != null);
        try std.testing.expectEqual(@as(usize, 1), self.opens);
        try std.testing.expect(self.reads > 0);
        return self;
    }
    fn workerOnly(self: *StreamingRun) music.MusicSourceProviderV1.Error!void {
        if (!self.run.owner.worker_guard.load(.acquire) or self.run.owner.control_guard.load(.acquire)) {
            self.wrong_owner = true;
            return error.InvalidSource;
        }
    }
    fn open(raw: *anyopaque, request: music.MusicSourceProviderV1.Request) music.MusicSourceProviderV1.Error!music.MusicSourceProviderV1.Opened {
        const self: *StreamingRun = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        if (self.file != null or request.asset_generation != 1402 or request.sound_id != self.sound_id or request.encoded_bytes != self.encoded_bytes or !std.mem.eql(u8, &request.bank_hash, &self.bank_hash) or !std.mem.eql(u8, &request.encoded_hash, &self.encoded_hash)) return error.InvalidSource;
        self.file = self.temporary.dir.openFile(std.testing.io, "unrelated.opus", .{}) catch return error.SourceUnavailable;
        self.opens += 1;
        return .{ .token = 1, .encoded_bytes = self.encoded_bytes };
    }
    fn read(raw: *anyopaque, token: u64, offset: u64, output: []u8) music.MusicSourceProviderV1.Error!void {
        const self: *StreamingRun = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        if (token != 1 or offset > self.encoded_bytes or output.len > self.encoded_bytes - offset) return error.InvalidSource;
        const file = self.file orelse return error.InvalidSource;
        self.read_attempts += 1;
        const count = file.readPositionalAll(std.testing.io, output, offset) catch return error.SourceReadFailed;
        if (count != output.len) return error.SourceReadFailed;
        self.reads += 1;
    }
    fn close(raw: *anyopaque, token: u64) music.MusicSourceProviderV1.Error!void {
        const self: *StreamingRun = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        if (token != 1) return error.InvalidSource;
        const file = self.file orelse return error.InvalidSource;
        file.close(std.testing.io);
        self.file = null;
        self.closes += 1;
    }
    pub fn finish(self: *StreamingRun) !void {
        try self.run.owner.shutdown();
        for (0..8) |_| {
            try self.run.pump();
            _ = try self.run.owner.workerOneV1();
            try advance(self.run, 256);
        }
        try self.run.pump();
        for (0..8) |_| {
            const report = self.run.owner.destroyQuiescent() catch |err| switch (err) {
                error.DrainPending => {
                    _ = try self.run.owner.workerOneV1();
                    continue;
                },
                else => return err,
            };
            try std.testing.expectEqual(@as(u64, 0), report.sample_leases);
            try std.testing.expectEqual(@as(u64, 0), report.live_instances);
            try std.testing.expect(!self.wrong_owner);
            try std.testing.expectEqual(self.opens, self.closes);
            try std.testing.expect(self.file == null);
            a.destroy(self.run.renderer);
            a.destroy(self.run.control);
            a.destroy(self.run);
            self.temporary.cleanup();
            if (self.init_probe) |probe| {
                probe.run_drained = true;
                probe.temporary_cleaned = true;
                probe.opens = self.opens;
                probe.read_attempts = self.read_attempts;
                probe.closes = self.closes;
                probe.wrong_owner = self.wrong_owner;
                probe.sample_leases = report.sample_leases;
                probe.live_instances = report.live_instances;
            }
            const self_allocator = self.self_allocator;
            self_allocator.destroy(self);
            return;
        }
        return error.DrainPending;
    }
};

//! Isolated authored/file-backed fixture for the public stream recorder.
//! Deliberately imports no test root and changes no existing fixture behavior.
//! The unchanged planner WAV is compiled through the normal media pipeline;
//! loaded bank tables, PCM, readiness, and receipts are never manufactured.
const std = @import("std");
pub const authored = @import("sme-runtime-resident-fills-fixture");
const compiler = @import("sme-compiler");
const media = @import("sme-media-pipeline");
const bank = @import("sme-bank");
const opus = @import("sme-opus");
pub const music = authored.music;
pub const rt = authored.audio.runtime;
pub const a = std.testing.allocator;
const t = std.testing;
pub const span: u64 = 28_800;
pub const record_capacity: usize = 4096;

fn replace(text: *[]u8, old: []const u8, new: []const u8) !void {
    if (std.mem.indexOf(u8, text.*, old) == null) return error.MissingAuthoredText;
    const changed = try std.mem.replaceOwned(u8, a, text.*, old, new);
    a.free(text.*);
    text.* = changed;
}
const Sources = struct {
    reads: usize = 0,
    fn read(raw: *anyopaque, allocator: std.mem.Allocator, source: compiler.SoundSource, limit: usize) media.Error![]u8 {
        const self: *Sources = @ptrCast(@alignCast(raw));
        const wav = @import("sme-planner-compiler-fixture").meter_wav;
        if (!std.mem.eql(u8, source.path, "mono.wav")) return error.SourceReadFailed;
        if (wav.len > limit) return error.ResourceLimitExceeded;
        self.reads += 1;
        return allocator.dupe(u8, wav);
    }
};
pub fn build() ![]u8 {
    return buildWithSourceGain(null);
}
/// Change authoring input only, for an independently compiled wrong-bank fixture.
pub fn buildWithSourceGain(source_gain: ?i32) ![]u8 {
    var text = try authored.sourceText(a, .{ .fills = 1 });
    defer a.free(text);
    if (source_gain) |gain| {
        var buffer: [48]u8 = undefined;
        try replace(&text, "gain_db=-24", try std.fmt.bufPrint(&buffer, "gain_db={d}", .{gain}));
    }
    try replace(&text, "\"transitions\",\"bus\"", "\"transitions\",\"bus\",\"streaming\"");
    try replace(&text, "storage=\"resident\"", "storage=\"streaming\"");
    try replace(&text, "storage=\"streaming\"\nlayers={first=16,count=1}", "storage=\"resident\"\nlayers={first=16,count=1}");
    // Only musical coordinates change. The real WAV remains 192000 frames.
    try replace(&text, "tick=480", "tick=5760");
    try replace(&text, "\nend_tick=5760\n", "\nend_tick=38400\n");
    try replace(&text, "layers={first=", "loop_end=28800\nlayers={first=");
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
    try t.expectEqual(@as(usize, 2), sources.reads);
    const sound = loaded.tables.sounds[0];
    try t.expectEqual(bank.schema.Storage.streaming, sound.storage);
    try t.expectEqual(bank.schema.CodecKind.ogg_opus, loaded.tables.codecs[sound.codec].kind);
    try t.expectEqual(bank.schema.Storage.resident, loaded.tables.sounds[1].storage);
    for (loaded.tables.segments[0..4]) |segment| {
        try t.expectEqual(bank.schema.Storage.streaming, segment.storage);
        try t.expectEqual(@as(u64, 192000), segment.frames);
        try t.expectEqual(span, segment.loop_end);
        try t.expectEqual(@as(u32, 4), segment.layers.count);
    }
    a.free(result.report.storage_decisions);
    return result.bytes;
}

pub const default_config: music.MusicRuntimeConfigV1 = .{
    .kind = .offline,
    .control_driver = .integrated,
    .quantum_frames = 256,
    .streamed_fill_mode = .rolling_high_watermark,
};
pub const Files = struct {
    run: *authored.Run,
    temporary: std.testing.TmpDir,
    bank_hash: [32]u8,
    sound_id: u64,
    hash: [32]u8,
    length: u64,
    file: ?std.Io.File = null,
    opens: usize = 0,
    reads: usize = 0,
    closes: usize = 0,
    wrong_owner: bool = false,
    // Real provider latency only; never changes the decoded bytes or facts.
    read_delay_ns: i64 = 0,
    delayed_reads: usize = 0,
    short_reads: usize = 0,
    fail_read: bool = false,
    failed_reads: usize = 0,
    fn createUnloaded(bytes: []const u8, config: music.MusicRuntimeConfigV1) !*Files {
        return createUnloadedAllocator(bytes, config, a);
    }
    fn createUnloadedAllocator(bytes: []const u8, config: music.MusicRuntimeConfigV1, owner_allocator: std.mem.Allocator) !*Files {
        var loaded = try bank.MusicBank.load(a, bytes);
        defer loaded.deinit();
        const sound = loaded.tables.sounds[0];
        const run = try authored.Run.createWithOwnerAllocator(config, owner_allocator);
        errdefer run.finish() catch unreachable;
        const self = try a.create(Files);
        self.* = .{ .run = run, .temporary = std.testing.tmpDir(.{}), .bank_hash = loaded.content_hash, .sound_id = sound.key.id, .hash = sound.audio_hash, .length = sound.blob_length };
        errdefer {
            self.temporary.cleanup();
            a.destroy(self);
        }
        try self.temporary.dir.writeFile(std.testing.io, .{ .sub_path = "music.opus", .data = loaded.tables.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)] });
        return self;
    }
    pub fn create(bytes: []const u8, config: music.MusicRuntimeConfigV1) !*Files {
        const ready = try createReadyUnacknowledged(bytes, config);
        errdefer ready.files.finish() catch unreachable;
        try ready.files.run.owner.acknowledgeLoad(ready.ticket);
        return ready.files;
    }
    /// Real ready result with the exact acknowledgement still owed by the host.
    pub fn createReadyUnacknowledged(bytes: []const u8, config: music.MusicRuntimeConfigV1) !struct { files: *Files, ticket: music.MusicLoadTicketV1 } {
        const ready = try createReadyAllocator(bytes, config, a);
        return .{ .files = ready.files, .ticket = ready.ticket };
    }
    pub fn createWithOwnerAllocator(bytes: []const u8, config: music.MusicRuntimeConfigV1, owner_allocator: std.mem.Allocator) !*Files {
        const ready = try createReadyAllocator(bytes, config, owner_allocator);
        errdefer ready.files.finish() catch unreachable;
        try ready.files.run.owner.acknowledgeLoad(ready.ticket);
        return ready.files;
    }
    fn createReadyAllocator(bytes: []const u8, config: music.MusicRuntimeConfigV1, owner_allocator: std.mem.Allocator) !struct { files: *Files, ticket: music.MusicLoadTicketV1 } {
        const self = try createUnloadedAllocator(bytes, config, owner_allocator);
        errdefer self.finish() catch unreachable;
        const run = self.run;
        const ticket = try run.owner.loadBankWithSources(bytes, .{ .context = self, .open = open, .read_at = read, .close = close });
        try t.expect(try run.owner.workerOneV1());
        var value = try run.owner.pollLoad(ticket);
        if (config.streaming_reservation == .release_profile) {
            // A preattached shared Service splits real content preparation and
            // provider preparation around Control's authenticated identity.
            try self.expectLoadStatus("content admission", value, .pending);
            try t.expectEqual(@as(usize, 0), self.opens);
            try t.expectEqual(@as(usize, 0), self.reads);
            try t.expect(try run.owner.workerOneV1());
            value = try run.owner.pollLoad(ticket);
        }
        try self.expectLoadStatus("source readiness", value, .ready);
        run.bank = value.ready.bank;
        try t.expectEqual(@as(usize, 1), self.opens);
        return .{ .files = self, .ticket = ticket };
    }
    pub fn expectLoadRejected(bytes: []const u8, config: music.MusicRuntimeConfigV1, expected: music.MusicRuntimeFailureV1) !void {
        const self = try createUnloaded(bytes, config);
        defer self.finish() catch unreachable;
        const owner = self.run.owner;
        const ticket = try owner.loadBankWithSources(bytes, .{ .context = self, .open = open, .read_at = read, .close = close });
        try t.expect(try owner.workerOneV1());
        const value = try owner.pollLoad(ticket);
        try self.expectLoadStatus("expected rejection", value, .failed);
        if (value.failed != expected) self.reportLoadStatus("wrong rejection reason", value);
        try t.expectEqual(expected, value.failed);
        // Capability validation precedes source preparation. No loaded owner
        // exists to replay, and rejection must not open or read the provider.
        try t.expectEqual(@as(usize, 0), self.opens);
        try t.expectEqual(@as(usize, 0), self.reads);
        try t.expect(self.run.bank == null and owner.generation == null);
        try owner.acknowledgeLoad(ticket);
    }
    fn reportLoadStatus(self: *Files, stage: []const u8, value: music.MusicLoadStatusV1) void {
        const config = self.run.owner.config_v1;
        std.debug.print("stream fixture load {s}: fill={s}, snapshot={s}, reservation={s}, seed={d}, quantum={d}, status={any}\n", .{ stage, @tagName(config.streamed_fill_mode), @tagName(config.snapshot_profile), @tagName(config.streaming_reservation), config.seed, config.quantum_frames, value });
    }
    fn expectLoadStatus(self: *Files, stage: []const u8, value: music.MusicLoadStatusV1, expected: std.meta.Tag(music.MusicLoadStatusV1)) !void {
        if (std.meta.activeTag(value) != expected) self.reportLoadStatus(stage, value);
        try t.expectEqual(expected, std.meta.activeTag(value));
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
        if (self.file != null or request.sound_id != self.sound_id or request.asset_generation != 1402 or request.encoded_bytes != self.length or !std.mem.eql(u8, &request.bank_hash, &self.bank_hash) or !std.mem.eql(u8, &request.encoded_hash, &self.hash)) return error.InvalidSource;
        self.file = self.temporary.dir.openFile(std.testing.io, "music.opus", .{}) catch return error.SourceUnavailable;
        self.opens += 1;
        return .{ .token = 1, .encoded_bytes = self.length };
    }
    fn read(raw: *anyopaque, token: u64, offset: u64, output: []u8) music.MusicSourceProviderV1.Error!void {
        const self: *Files = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        if (token != 1 or offset > self.length or output.len > self.length - offset) return error.InvalidSource;
        const file = self.file orelse return error.InvalidSource;
        self.reads += 1;
        if (self.fail_read) {
            self.failed_reads += 1;
            return error.SourceReadFailed;
        }
        if (self.read_delay_ns > 0) {
            std.Io.sleep(std.testing.io, .fromNanoseconds(self.read_delay_ns), .awake) catch return error.SourceReadFailed;
            self.delayed_reads += 1;
        }
        const count = file.readPositionalAll(std.testing.io, output, offset) catch return error.SourceReadFailed;
        if (count != output.len) {
            self.short_reads += 1;
            return error.SourceReadFailed;
        }
    }
    fn close(raw: *anyopaque, token: u64) music.MusicSourceProviderV1.Error!void {
        const self: *Files = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        if (token != 1) return error.InvalidSource;
        const file = self.file orelse return error.InvalidSource;
        file.close(std.testing.io);
        self.file = null;
        self.closes += 1;
    }
    /// Fault setup changes the real source file after authenticated loading.
    /// The existing opened descriptor observes EOF; no Worker fact is injected.
    pub fn truncateSource(self: *Files) !void {
        const file = self.file orelse return error.InvalidSource;
        try t.expectEqual(self.length, (try file.stat(std.testing.io)).size);
        try self.temporary.dir.writeFile(std.testing.io, .{ .sub_path = "music.opus", .data = &.{} });
        try t.expectEqual(@as(u64, 0), (try file.stat(std.testing.io)).size);
    }
    pub fn workerDrain(self: *Files) !void {
        for (0..rt.streaming.release_profile.job_capacity + 1) |_| if (!try self.run.owner.workerOneV1()) return;
        return error.WorkerQueueDidNotDrain;
    }
    pub fn finish(self: *Files) !void {
        // Failed replay remains failed; teardown must not certify its prefix.
        self.read_delay_ns = 0;
        self.run.owner.failRecordingV1();
        try self.run.owner.shutdown();
        for (0..rt.streaming.release_profile.max_streams + 8) |_| {
            try self.run.pump();
            try self.workerDrain();
            a.free(try self.run.render(256));
            try self.run.pump();
            const report = self.run.owner.destroyQuiescent() catch |err| switch (err) {
                error.DrainPending => continue,
                else => return err,
            };
            try t.expectEqual(@as(u64, 0), report.sample_leases);
            try t.expectEqual(@as(u64, 0), report.live_instances);
            try t.expectEqual(self.opens, self.closes);
            try t.expect(self.file == null and !self.wrong_owner);
            a.destroy(self.run.renderer);
            a.destroy(self.run.control);
            a.destroy(self.run);
            self.temporary.cleanup();
            a.destroy(self);
            return;
        }
        return error.DrainPending;
    }
};

pub fn opusOracle(bytes: []const u8) ![]f32 {
    var loaded = try bank.MusicBank.load(a, bytes);
    defer loaded.deinit();
    const sound = loaded.tables.sounds[0];
    const encoded = loaded.tables.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)];
    var scan = try opus.inspect(a, encoded);
    defer scan.deinit();
    try t.expectEqual(@as(u8, 1), scan.info.channels);
    try t.expectEqual(sound.frames, scan.info.audible_frames);
    var decoder = try opus.Decoder.prepare(a, scan.info, opus.scanReader(&scan), scan.packets[2].byte_offset);
    defer decoder.deinit();
    const pcm = try a.alloc(f32, @intCast(scan.info.audible_frames));
    errdefer a.free(pcm);
    const decoded = try decoder.decode(pcm);
    try t.expect(decoded.eos);
    try decoder.validatePayloadToEnd();
    return pcm;
}
pub fn expectOpusPcm(oracle: []const f32, cursor: u64, segment: usize, pcm: []const f32) !void {
    try t.expect(pcm.len % 2 == 0);
    const matrix = try rt.channel_layout.Matrix.compile(rt.channel_layout.mono, rt.channel_layout.stereo);
    const gain = std.math.pow(f32, 10, authored.gains_db[segment] / 20);
    for (0..pcm.len / 2) |frame| {
        var expected = [_]f32{ 0, 0 };
        const sample = oracle[@as(usize, @intCast(cursor)) + frame];
        for (0..4) |_| matrix.addFrame(&.{sample}, &expected, gain);
        // Independent full-file decode versus seek/window decoding tolerance.
        try t.expectApproxEqAbs(expected[0], pcm[frame * 2], 0.00002);
        try t.expectApproxEqAbs(expected[1], pcm[frame * 2 + 1], 0.00002);
    }
}

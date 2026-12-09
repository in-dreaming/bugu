//! Authored emergency fixture. Real compiler/media passes, file-backed Worker
//! reads, and the public offline backend; completed bank bytes are never edited.
const std = @import("std");
const bank = @import("sme-bank");
const compiler = @import("sme-compiler");
const media = @import("sme-media-pipeline");
const curves = @import("sme-layer-curve-fixture");
const gains = @import("sme-runtime-layer-gain-fixture");
pub const runtime = @import("sme-runtime-v1-fixture");
const f = runtime;
pub const music = runtime.music;
pub const a = std.testing.allocator;
pub const source_count = 4;
pub const state = gains.state;
pub const original = music.SegmentId.fromName("segment") catch unreachable;
pub const fallback = music.SegmentId.fromName("fallback") catch unreachable;
pub const parameter = gains.parameter;
pub const transition_state = music.MusicStateId.fromName("successor-state") catch unreachable;
pub const transition_segment = music.SegmentId.fromName("successor-segment") catch unreachable;
pub const fallback_sound = bank.schema.music.hashName("fallback-stem") catch unreachable;
pub const fallback_layers = [_]music.LayerId{
    music.LayerId.fromName("fallback-left") catch unreachable,
    music.LayerId.fromName("fallback-right") catch unreachable,
};
pub fn bindings(ramp: u64) [6]music.MusicLayerGainBindingV1 {
    var result: [6]music.MusicLayerGainBindingV1 = undefined;
    const initial = gains.bindings(ramp);
    @memcpy(result[0..4], &initial);
    for (fallback_layers, result[4..]) |id, *binding| binding.* = .{ .layer = id, .parameter = parameter, .ramps = .{ .attack = .{ .frames = ramp }, .release = .{ .frames = ramp } } };
    return result;
}
fn replace(text: *[]u8, old: []const u8, new: []const u8) !void {
    const result = try std.mem.replaceOwned(u8, a, text.*, old, new);
    a.free(text.*);
    text.* = result;
}
pub fn build(emergency: bool) ![]u8 {
    return buildVariant(emergency, false, false, false);
}
pub fn buildTransition() ![]u8 {
    return buildVariant(true, true, false, false);
}
fn buildVariant(emergency: bool, transition: bool, streaming_target: bool, bar_clock: bool) ![]u8 {
    var text = try a.dupe(u8, curves.project);
    defer a.free(text);
    try replace(&text, "\"bus\",\"curves\"", "\"bus\",\"curves\",\"logic\",\"streaming\"");
    if (transition) try replace(&text, "\"streaming\"", "\"streaming\",\"transitions\"");
    try replace(&text, "layers={first=0,count=1}", "layers={first=0,count=4}\nstorage=\"streaming\"");
    var all: std.Io.Writer.Allocating = .init(a);
    defer all.deinit();
    try all.writer.writeAll(text);
    for (2..5) |index| try all.writer.print("\n[[sounds]]\nid=\"stem{d}\"\nsource=\"curve-stem.wav\"\n[[layers]]\nid=\"layer{d}\"\nsegment=\"segment\"\nsound=\"stem{d}\"\nbus=\"master\"\ngain_curve=\"gain-db\"\n", .{ index, index, index });
    try all.writer.writeAll(
        \\[[sounds]]
        \\id="fallback-stem"
        \\source="curve-stem.wav"
        \\[[segments]]
        \\id="fallback"
        \\theme="theme"
        \\tempo="clock"
        \\storage="resident"
        \\emergency=true
        \\layers={first=4,count=2}
        \\cues={first=2,count=2}
        \\[[layers]]
        \\id="fallback-left"
        \\segment="fallback"
        \\sound="fallback-stem"
        \\bus="master"
        \\gain_curve="gain-db"
        \\[[layers]]
        \\id="fallback-right"
        \\segment="fallback"
        \\sound="fallback-stem"
        \\bus="master"
        \\gain_curve="gain-db"
        \\[[cues]]
        \\id="fallback-entry"
        \\segment="fallback"
        \\kind="entry"
        \\[[cues]]
        \\id="fallback-exit"
        \\segment="fallback"
        \\kind="exit"
        \\tick=800
        \\[[parameters]]
        \\id="gain-driver"
        \\minimum=0
        \\maximum=1
        \\initial=1
        \\
    );
    if (transition) try all.writer.writeAll(
        \\[[states]]
        \\id="successor-state"
        \\theme="theme"
        \\selector="successor-selector"
        \\[[selectors]]
        \\id="successor-selector"
        \\candidates={first=1,count=1}
        \\[[candidates]]
        \\id="successor-candidate"
        \\segment="successor-segment"
        \\[[segments]]
        \\id="successor-segment"
        \\theme="theme"
        \\tempo="clock"
        \\storage="resident"
        \\layers={first=6,count=1}
        \\cues={first=4,count=2}
        \\[[layers]]
        \\id="successor-layer"
        \\segment="successor-segment"
        \\sound="fallback-stem"
        \\bus="master"
        \\[[cues]]
        \\id="successor-entry"
        \\segment="successor-segment"
        \\kind="entry"
        \\[[cues]]
        \\id="successor-exit"
        \\segment="successor-segment"
        \\kind="exit"
        \\tick=800
        \\[[fills]]
        \\id="successor-unused-empty-fill"
        \\source_exit="exit"
        \\target_entry="successor-entry"
        \\steps={first=0,count=0}
        \\[[transitions]]
        \\id="to-successor"
        \\from="idle"
        \\to="successor-state"
        \\selector="successor-selector"
        \\source_exit="exit"
        \\target_entry="successor-entry"
        \\sync="next_bar"
        \\fallback="next_boundary"
        \\compatibility=24
        \\paths={first=0,count=1}
        \\[[transition_paths]]
        \\id="successor-path"
        \\transition="to-successor"
        \\source_exit="exit"
        \\target_entry="successor-entry"
        \\handoff="hard_cut"
        \\
    );
    try all.writer.writeAll(gains.logic_source);
    var authored = try a.dupe(u8, all.written());
    defer a.free(authored);
    // Normalize the authored clock before compilation, preserving the source
    // PCM length. The borrowed curve project had a nonlooping 800-tick clock;
    // it was not a coherent repeated-loop fixture for these runtime consumers.
    // Default: 600 BPM, PPQ960, one eighth-note bar = 480 ticks = 2400 frames.
    // Observed-bar variant: one quarter-note bar = 960 ticks = 4800 frames,
    // with genuinely doubled SOURCE WAV input supplied by the resolver below.
    try replace(&authored, "ppq=960", if (bar_clock)
        "ppq=960\nloop_present=true\nloop_start_tick=0\nloop_end_tick=960"
    else
        "ppq=960\nloop_present=true\nloop_start_tick=0\nloop_end_tick=480");
    try replace(&authored, "tick=800", if (bar_clock) "tick=960" else "tick=480");
    try replace(&authored, "start_milli_bpm=1000000", "start_milli_bpm=600000");
    try replace(&authored, "end_milli_bpm=1000000", if (bar_clock)
        "end_milli_bpm=600000\nnumerator=1\ndenominator=4"
    else
        "end_milli_bpm=600000\nnumerator=1\ndenominator=8");
    if (streaming_target) {
        try replace(&authored, "storage=\"resident\"\nlayers={first=6,count=1}", "storage=\"streaming\"\nlayers={first=6,count=4}");
        try replace(&authored, "id=\"successor-layer\"\nsegment=\"successor-segment\"\nsound=\"fallback-stem\"", "id=\"successor-layer\"\nsegment=\"successor-segment\"\nsound=\"stem\"");
        var extra: std.Io.Writer.Allocating = .init(a);
        defer extra.deinit();
        try extra.writer.writeAll(authored);
        for (2..5) |index| try extra.writer.print("\n[[layers]]\nid=\"successor-layer{d}\"\nsegment=\"successor-segment\"\nsound=\"stem{d}\"\nbus=\"master\"\n", .{ index, index });
        const expanded = try a.dupe(u8, extra.written());
        a.free(authored);
        authored = expanded;
    }
    var ast = try compiler.parse(a, authored);
    defer ast.deinit();
    // Ordinary authoring before compilation, never a completed-bank patch.
    if (emergency) @constCast(ast.tables.segments)[0].fallback_segment = 1;
    if (streaming_target) @constCast(ast.tables.segments)[2].fallback_segment = 1;
    @constCast(ast.tables.curve_points)[0].value = 0;
    @constCast(ast.tables.curve_points)[1].value = 0.125;
    @constCast(ast.tables.curve_points)[2].value = 0.25;
    for (@constCast(ast.tables.layers)) |*layer| layer.gain_db = -6;
    var sources: Sources = .{ .double_frames = bar_clock };
    var pipeline: media.Pipeline = .{ .resolver = .{ .context = &sources, .read = Sources.read } };
    var registry = try curves.registry(&pipeline);
    try @import("sme-logic-compiler").install(&registry);
    if (transition) try @import("sme-transition-compiler").install(&registry);
    var produced = try registry.compileAST(a, &ast);
    defer produced.deinit();
    return bank.build(a, produced.ir);
}
const Sources = struct {
    original: curves.Sources = .{},
    double_frames: bool = false,
    fn read(raw: *anyopaque, allocator: std.mem.Allocator, input: compiler.SoundSource, limit: usize) media.Error![]u8 {
        const self: *Sources = @ptrCast(@alignCast(raw));
        const source_bytes = try curves.Sources.read(&self.original, allocator, input, limit);
        if (!self.double_frames) return source_bytes;
        defer allocator.free(source_bytes);
        // Fixture source is canonical mono PCM16 WAV with a 44-byte header.
        // Repeat SOURCE samples and fix SOURCE container lengths, then run the
        // unchanged genuine importer/encoder/quality/index/compiler pipeline.
        if (source_bytes.len != 4844 or !std.mem.eql(u8, source_bytes[36..40], "data")) return error.SourceReadFailed;
        const data = source_bytes[44..];
        const length = 44 + data.len * 2;
        if (length > limit) return error.ResourceLimitExceeded;
        const output = try allocator.alloc(u8, length);
        @memcpy(output[0..44], source_bytes[0..44]);
        @memcpy(output[44..][0..data.len], data);
        @memcpy(output[44 + data.len ..], data);
        std.mem.writeInt(u32, output[4..8], @intCast(length - 8), .little);
        std.mem.writeInt(u32, output[40..44], @intCast(data.len * 2), .little);
        return output;
    }
};
// Only the music owner uses the supplied allocator. Its create/destroy APIs
// retain that allocator themselves; host fixture allocations still use `a`.
fn createRun(config: music.MusicRuntimeConfigV1, allocator: std.mem.Allocator) !*runtime.Run {
    const control = try runtime.audio.ControlRuntime.create(a);
    errdefer a.destroy(control);
    const renderer = try a.create(runtime.audio.RuntimeRenderer);
    errdefer a.destroy(renderer);
    renderer.* = runtime.audio.RuntimeRenderer.init(control, 48000);
    const owner = try music.MusicRuntime.createV1(allocator, control, renderer, config);
    const run = try a.create(runtime.Run);
    run.* = .{ .control = control, .renderer = renderer, .owner = owner, .backend = try runtime.audio.RuntimeOfflineBackend.init(renderer, config.quantum_frames, 2) };
    return run;
}
pub const Files = struct {
    const Descriptor = struct { id: u64, hash: [32]u8, length: u64 };
    temporary: std.testing.TmpDir,
    bytes: []u8,
    descriptors: [source_count]Descriptor,
    files: [source_count]?std.Io.File = @splat(null),
    run: *f.Run,
    reads: usize = 0,
    opens: usize = 0,
    closes: usize = 0,
    open_attempts: usize = 0,
    close_attempts: usize = 0,
    fail_open_call: ?usize = null,
    fail_close_once: bool = false,
    wrong_owner: bool = false,
    fail_read: bool = false,
    failed_reads: usize = 0,
    pub fn create(emergency: bool) !*Files {
        return createWithRamp(emergency, 32);
    }
    pub fn createWithRamp(emergency: bool, ramp: u64) !*Files {
        return createWithOwnerAllocator(emergency, ramp, a);
    }
    pub fn createWithOwnerAllocator(emergency: bool, ramp: u64, allocator: std.mem.Allocator) !*Files {
        const list = bindings(ramp);
        return createBank(try build(emergency), .{ .kind = .offline, .control_driver = .integrated, .quantum_frames = 64, .layer_gain = .{ .bindings = &list } }, 4, allocator);
    }
    pub fn createExactStopRamp() !*Files {
        const list = bindings(32);
        // Public offline quantum 1 is supported. This case collects between
        // individual release-ramp samples; quantum 64 generates ahead and
        // cannot expose the required stop+1 / switch-at-stop+16 boundary.
        return createBank(try build(true), .{ .kind = .offline, .control_driver = .integrated, .quantum_frames = 1, .layer_gain = .{ .bindings = &list } }, 4, a);
    }
    pub fn createTransition() !*Files {
        const list = bindings(32);
        return createBank(try buildTransition(), .{ .kind = .offline, .control_driver = .integrated, .quantum_frames = 64, .layer_gain = .{ .bindings = &list } }, 4, a);
    }
    pub fn createObservedBar() !*Files {
        return createObserved(false);
    }
    pub fn createStreamingTransition() !*Files {
        return createObserved(true);
    }
    fn createObserved(transition: bool) !*Files {
        const list = bindings(32);
        return createBank(try buildVariant(true, transition, transition, true), .{ .kind = .offline, .control_driver = .integrated, .quantum_frames = 64, .layer_gain = .{ .bindings = &list, .parameter_sampling = .observed_control_v1 } }, 4, a);
    }
    fn createBank(bytes: []u8, config: music.MusicRuntimeConfigV1, layers: u32, allocator: std.mem.Allocator) !*Files {
        errdefer a.free(bytes);
        var loaded = try bank.MusicBank.load(a, bytes);
        defer loaded.deinit();
        // Inspect genuine compiler/loader output. These assertions never edit
        // the bank, its decoded media, or the runtime's source coordinates.
        const frames = loaded.tables.segments[0].frames;
        try std.testing.expect(frames == 2400 or frames == 4800);
        const ticks: u64 = if (frames == 2400) 480 else 960;
        for (loaded.tables.segments) |segment| {
            try std.testing.expectEqual(frames, segment.frames);
            try std.testing.expectEqual(@as(u64, 0), segment.loop_start);
            try std.testing.expectEqual(frames, segment.loop_end);
            const tempo = loaded.tables.tempos[segment.tempo];
            try std.testing.expectEqual(frames, tempo.total_frames);
            try std.testing.expectEqual(ticks, tempo.total_ticks);
            try std.testing.expectEqual(@as(u8, 1), tempo.loop_present);
            try std.testing.expectEqual(@as(u64, 0), tempo.loop_start_tick);
            try std.testing.expectEqual(ticks, tempo.loop_end_tick);
            const span = loaded.tables.tempo_spans[tempo.spans.first];
            try std.testing.expect(span.start_milli_bpm == 600000 and span.end_milli_bpm == 600000);
            try std.testing.expect(span.numerator == 1 and span.denominator == (if (frames == 2400) @as(u8, 8) else @as(u8, 4)));
        }
        for (loaded.tables.cues) |cue| if (cue.kind == .exit)
            try std.testing.expectEqual(loaded.tables.segments[cue.segment].frames, cue.frame);
        const self = try a.create(Files);
        errdefer a.destroy(self);
        self.* = .{ .temporary = std.testing.tmpDir(.{}), .bytes = bytes, .descriptors = undefined, .run = try createRun(config, allocator) };
        for (loaded.tables.sounds[0..source_count], 0..) |sound, i| {
            try std.testing.expectEqual(bank.schema.Storage.streaming, sound.storage);
            try std.testing.expectEqual(loaded.tables.segments[0].frames, sound.frames);
            try std.testing.expect(sound.frames == 2400 or sound.frames == 4800);
            var path: [32]u8 = undefined;
            try self.temporary.dir.writeFile(std.testing.io, .{ .sub_path = try std.fmt.bufPrint(&path, "{d}.opus", .{i}), .data = loaded.tables.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)] });
            self.descriptors[i] = .{ .id = sound.key.id, .hash = sound.audio_hash, .length = sound.blob_length };
        }
        try std.testing.expectEqual(layers, loaded.tables.segments[0].layers.count);
        try std.testing.expectEqual(bank.schema.Storage.resident, loaded.tables.sounds[4].storage);
        return self;
    }
    fn provider(self: *Files) music.MusicSourceProviderV1 {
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
            if (self.files[i] != null or request.asset_generation != 12 or request.encoded_bytes != desc.length or !std.mem.eql(u8, &request.encoded_hash, &desc.hash)) return error.InvalidSource;
            var path: [32]u8 = undefined;
            const name = std.fmt.bufPrint(&path, "{d}.opus", .{i}) catch return error.InvalidSource;
            self.files[i] = self.temporary.dir.openFile(std.testing.io, name, .{}) catch return error.SourceUnavailable;
            self.opens += 1;
            return .{ .token = i + 1, .encoded_bytes = desc.length };
        };
        return error.SourceUnavailable;
    }
    fn read(raw: *anyopaque, token: u64, offset: u64, destination: []u8) music.MusicSourceProviderV1.Error!void {
        const self: *Files = @ptrCast(@alignCast(raw));
        try self.workerOnly();
        if (token == 0 or token > source_count) return error.InvalidSource;
        const file = self.files[@intCast(token - 1)] orelse return error.InvalidSource;
        self.reads += 1;
        if (self.fail_read) {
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
    pub fn load(self: *Files) !void {
        const ticket = try self.run.owner.loadBankWithSources(self.bytes, self.provider());
        try std.testing.expect(try self.run.owner.workerOneV1());
        const loaded = try self.run.owner.pollLoad(ticket);
        try std.testing.expect(loaded == .ready);
        self.run.bank = loaded.ready.bank;
        try self.run.owner.acknowledgeLoad(ticket);
    }
    pub fn finish(self: *Files) !void {
        try self.run.owner.shutdown();
        for (0..4) |_| {
            try self.run.pump();
            for (0..source_count) |_| _ = try self.run.owner.workerOneV1();
            const pcm = try self.run.render(256);
            a.free(pcm);
        }
        try self.run.pump();
        for (0..source_count + 2) |_| {
            _ = self.run.owner.destroyQuiescent() catch |err| switch (err) {
                error.DrainPending => {
                    _ = try self.run.owner.workerOneV1();
                    continue;
                },
                else => return err,
            };
            a.destroy(self.run.renderer);
            a.destroy(self.run.control);
            a.destroy(self.run);
            try std.testing.expect(!self.wrong_owner);
            try std.testing.expectEqual(self.opens, self.closes);
            self.temporary.cleanup();
            a.free(self.bytes);
            a.destroy(self);
            return;
        }
        return error.DrainPending;
    }
};

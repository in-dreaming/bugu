//! New bounded owned-stream-stage fixture. Source-only and memory-only.
//! No old streaming root/Rig/finalization driver, files, socket or device access.
//! Every build uses the genuine media/compiler/bank loader. Stream PCM comes
//! from real encoded Opus; no source/decoder/readiness outcomes are injected.
const std = @import("std");
const audio = @import("bugu_audio");
const bank = @import("sme-bank");
const s = bank.schema;
const compiler = @import("sme-compiler");
const media = @import("sme-media-pipeline");
const opus = @import("sme-opus");
const voice = audio.runtime.virtual_voice;
pub const sample_rate: u32 = 48_000;
pub const source_frames: u32 = 384_000;
pub const stem_count: usize = 4;
pub const resident_limit_bytes: u64 = 16 * 1024 * 1024;
pub const state = audio.music.MusicStateId.fromName("owned-stream-state") catch unreachable;
pub const segment_id = s.music.hashName("owned-stream-segment") catch unreachable;
pub const sound_ids = [_]u64{
    s.music.hashName("owned-stream-0") catch unreachable,
    s.music.hashName("owned-stream-1") catch unreachable,
    s.music.hashName("owned-stream-2") catch unreachable,
    s.music.hashName("owned-stream-3") catch unreachable,
};
const source_paths = [_][]const u8{ "owned-stream-0.wav", "owned-stream-1.wav", "owned-stream-2.wav", "owned-stream-3.wav" };
const periods = [_]u32{ 97, 149, 211, 307 };
pub const source_wav_bytes: usize = 68 + @as(usize, source_frames) * 2;
pub const decoded_plain_bytes: u64 = @as(u64, source_frames) * 4 * stem_count;

/// Independent fixed source, not derived from any runtime output. The slow
/// amplitude staircase makes restart/late-cursor errors distinguishable even
/// when a local triangle period happens to repeat. All samples are PCM16.
pub fn sourcePcm16(stem: usize, frame: u64) !i16 {
    if (stem >= stem_count or frame >= source_frames) return error.FixtureFrameOutOfRange;
    const period = periods[stem];
    const half: i64 = period / 2;
    const phase: i64 = @intCast(frame % period);
    const triangle = if (phase <= half) 2 * phase - half else 3 * half - 2 * phase;
    const amplitude: i64 = @intCast(512 + stem * 256 + frame / 2048);
    return @intCast(@divTrunc(triangle * amplitude, half));
}
/// Independent single-event PCM for the facade input. Not a Music bank sound;
/// the facade must copy/retain it and account for its own SampleOwner lifetime.
pub fn sfxPcm(frame: usize) f32 {
    const phase = frame % 127;
    return if (phase < 63) @as(f32, 0.125) else @as(f32, -0.125);
}
fn writeInt(comptime T: type, bytes: []u8, at: usize, value: T) void {
    std.mem.writeInt(T, bytes[at..][0..@sizeOf(T)], value, .little);
}
fn makeWav(a: std.mem.Allocator, stem: usize) std.mem.Allocator.Error![]u8 {
    const out = try a.alloc(u8, source_wav_bytes);
    @memset(out, 0);
    @memcpy(out[0..4], "RIFF");
    writeInt(u32, out, 4, @intCast(out.len - 8));
    @memcpy(out[8..16], "WAVEfmt ");
    writeInt(u32, out, 16, 40);
    writeInt(u16, out, 20, 0xfffe);
    writeInt(u16, out, 22, 1);
    writeInt(u32, out, 24, sample_rate);
    writeInt(u32, out, 28, sample_rate * 2);
    writeInt(u16, out, 32, 2);
    writeInt(u16, out, 34, 16);
    writeInt(u16, out, 36, 22);
    writeInt(u16, out, 38, 16);
    writeInt(u32, out, 40, 4); // mono front center
    writeInt(u16, out, 44, 1); // integer PCM subformat GUID
    @memcpy(out[46..60], &[_]u8{ 0, 0, 0, 0, 0x10, 0, 0x80, 0, 0, 0xaa, 0, 0x38, 0x9b, 0x71 });
    @memcpy(out[60..64], "data");
    writeInt(u32, out, 64, @intCast(out.len - 68));
    for (0..source_frames) |frame| writeInt(i16, out, 68 + frame * 2, sourcePcm16(stem, frame) catch unreachable);
    return out;
}
const Sources = struct {
    reads: [stem_count]usize = @splat(0),
    fn read(raw: *anyopaque, a: std.mem.Allocator, input: compiler.SoundSource, limit: usize) media.Error![]u8 {
        const self: *Sources = @ptrCast(@alignCast(raw));
        if (source_wav_bytes > limit) return error.ResourceLimitExceeded;
        for (source_paths, 0..) |path, i| if (std.mem.eql(u8, path, input.path)) {
            self.reads[i] += 1;
            return makeWav(a, i);
        };
        return error.SourceReadFailed;
    }
};

pub fn profileForPlatform(platform: s.Platform) voice.VoiceCapacityProfile {
    return .{
        .platform_id = platform.key.id,
        .platform_hash = platform.profile_hash,
        .segment_resident_limit_bytes = platform.resident_limit_bytes,
        .max_real_voices = 8, // four required stems + one independent SFX; no future-release credit
        .max_virtual_voices = 0,
        .max_groups = 8,
        .max_stingers = 0,
        .resident_budget_bytes = 64 * 1024 * 1024,
        .stream_budget_bytes = 192 * 1024 * 1024,
    };
}
pub fn admissionFromBank(a: std.mem.Allocator, compiled: []const u8) !voice.Admission {
    var loaded = try bank.MusicBank.load(a, compiled);
    defer loaded.deinit();
    const platform = loaded.tables.platforms[loaded.metadata.profile];
    return voice.admitWithPlatform(platform, profileForPlatform(platform));
}
pub fn buildPlain(a: std.mem.Allocator) ![]u8 { return build(a, false); }
pub fn buildStream(a: std.mem.Allocator) ![]u8 { return build(a, true); }
fn build(a: std.mem.Allocator, stream: bool) ![]u8 {
    var ast = try compiler.parse(a, authored_source);
    defer ast.deinit();
    if (ast.tables.platforms.len != 1 or ast.tables.sounds.len != stem_count or ast.tables.layers.len != stem_count or ast.tables.segments.len != 1) return error.FixtureSourceChanged;
    // This is authored AST before every producer. No compiled table mutation.
    // Keep identical names/string positions in both banks, including Platform.
    if (!stream) {
        ast.metadata.generation = 100;
        ast.metadata.required_capabilities &= ~s.bit(.streaming);
        @constCast(ast.tables.segments)[0].storage = .resident;
    }
    const platform = &@constCast(ast.tables.platforms)[ast.metadata.profile];
    platform.profile_hash = voice.platformHash(platform.*);
    const actual_platform = platform.*;
    _ = try voice.admitWithPlatform(actual_platform, profileForPlatform(actual_platform));
    var sources: Sources = .{};
    var pipeline: media.Pipeline = .{ .resolver = .{ .context = &sources, .read = Sources.read } };
    var registry: compiler.Registry = .{};
    try registry.registerMediaProviderContext(pipeline.provider());
    try @import("sme-tempo").install(&registry);
    try @import("sme-selection-compiler").install(&registry);
    try @import("sme-transition-compiler").install(&registry);
    try @import("sme-bus-compiler").install(&registry);
    var produced = try registry.compileAST(a, &ast);
    defer produced.deinit();
    const bytes = try bank.build(a, produced.ir);
    errdefer a.free(bytes);
    var loaded = try bank.MusicBank.load(a, bytes);
    defer loaded.deinit();
    try verify(&loaded, actual_platform, stream);
    for (sources.reads) |reads| if (reads != 1) return error.FixtureSourceChanged;
    return bytes;
}
fn verify(loaded: *const bank.MusicBank, actual_platform: s.Platform, stream: bool) !void {
    const t = loaded.tables;
    if (!std.meta.eql(actual_platform, t.platforms[loaded.metadata.profile])) return error.FixturePlatformChanged;
    _ = try voice.admitWithPlatform(t.platforms[loaded.metadata.profile], profileForPlatform(actual_platform));
    if (t.sounds.len != stem_count or t.layers.len != stem_count or t.segments.len != 1 or t.states.len != 1 or t.fills.len != 0 or t.transitions.len != 0 or t.transition_paths.len != 0 or loaded.bus_graph != null) return error.FixtureSourceChanged;
    const segment = t.segments[0];
    if (segment.key.id != segment_id or segment.layers.count != stem_count or segment.frames != source_frames or segment.loop_start != 0 or segment.loop_end != source_frames or segment.decoded_bytes != decoded_plain_bytes) return error.FixtureSourceChanged;
    for (t.layers) |layer| if (layer.required != 1 or layer.source_start != 0 or layer.gain_db != 0 or layer.gain_curve != s.none) return error.FixtureSourceChanged;
    for (t.sounds, sound_ids) |sound, id| {
        if (sound.key.id != id or sound.frames != source_frames or sound.channels != 1 or sound.layout != .mono or sound.channel_mask != 4 or sound.storage != (if (stream) s.Storage.streaming else s.Storage.resident) or t.codecs[sound.codec].kind != (if (stream) s.CodecKind.ogg_opus else s.CodecKind.pcm_f32le)) return error.FixtureSourceChanged;
        const report = t.import_reports[sound.import_report];
        if (report.source_format != .wav_integer or report.source_frames != source_frames or report.source_sample_rate != sample_rate or report.target_sample_rate != sample_rate or report.bypass != 1) return error.FixtureSourceChanged;
        if (stream and (sound.chunks.count == 0 or sound.seeks.count == 0)) return error.FixtureSourceChanged;
    }
}

/// Independent full-source decode reference: it does not call Runtime Service,
/// Ring, readiness or mixer. Encoded Opus is lossy, so its authentic decoded PCM
/// (not original WAV equality) is the reference for stream mixing/cursor tests.
pub const Oracle = struct {
    allocator: std.mem.Allocator,
    samples: [stem_count][]f32,
    pub fn init(a: std.mem.Allocator, compiled: []const u8) !Oracle {
        var loaded = try bank.MusicBank.load(a, compiled);
        defer loaded.deinit();
        if (loaded.tables.segments.len != 1 or loaded.tables.segments[0].layers.count != stem_count) return error.FixtureSourceChanged;
        var result: Oracle = .{ .allocator = a, .samples = undefined };
        var completed: usize = 0;
        errdefer for (result.samples[0..completed]) |samples| a.free(samples);
        for (loaded.tables.layers, 0..) |layer, i| {
            if (i >= stem_count or layer.source_start != 0 or layer.gain_db != 0) return error.FixtureSourceChanged;
            const sound = loaded.tables.sounds[layer.sound];
            const bytes = loaded.tables.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)];
            result.samples[i] = try a.alloc(f32, source_frames);
            completed += 1;
            if (sound.storage == .resident) {
                if (bytes.len != @as(usize, source_frames) * 4 or loaded.tables.codecs[sound.codec].kind != .pcm_f32le) return error.FixtureSourceChanged;
                for (result.samples[i], 0..) |*sample, frame| sample.* = @bitCast(std.mem.readInt(u32, bytes[frame * 4 ..][0..4], .little));
            } else {
                var scan = try opus.inspect(a, bytes);
                defer scan.deinit();
                if (scan.info.channels != 1 or scan.info.audible_frames != source_frames) return error.FixtureSourceChanged;
                var decoder = try opus.Decoder.prepare(a, scan.info, opus.scanReader(&scan), scan.packets[2].byte_offset);
                defer decoder.deinit();
                const decoded = try decoder.decode(result.samples[i]);
                if (!decoded.eos or decoded.frames != source_frames) return error.FixtureSourceChanged;
                try decoder.validatePayloadToEnd();
            }
            for (result.samples[i]) |sample| if (!std.math.isFinite(sample)) return error.FixtureSourceChanged;
        }
        if (completed != stem_count) return error.FixtureSourceChanged;
        return result;
    }
    pub fn deinit(self: *Oracle) void {
        for (self.samples) |samples| self.allocator.free(samples);
        self.* = undefined;
    }
    pub fn stemAt(self: *const Oracle, stem: usize, cursor: u64) !f64 {
        if (stem >= stem_count or cursor >= source_frames) return error.FixtureFrameOutOfRange;
        return @as(f64, self.samples[stem][@intCast(cursor)]) * @sqrt(@as(f64, 0.5));
    }
    pub fn stereoAt(self: *const Oracle, cursor: u64) !f32 {
        var sum: f64 = 0;
        for (0..stem_count) |i| sum += try self.stemAt(i, cursor);
        return @floatCast(sum);
    }
};

pub const authored_source =
    \\schema="bugu.music.source/v1"
    \\generation=101
    \\initial_state="owned-stream-state"
    \\profile="owned-stream-stage-platform"
    \\required_capabilities=["core","tempo","selection","bus","streaming"]
    \\[[platforms]]
    \\id="owned-stream-stage-platform"
    \\profile_hash="1111111111111111111111111111111111111111111111111111111111111111"
    \\resident_limit_bytes=16777216
    \\max_bank_bytes=16777216
    \\max_blob_bytes=8388608
    \\max_chunk_bytes=262144
    \\max_table_records=4096
    \\[[themes]]
    \\id="owned-stream-theme"
    \\initial_segment="owned-stream-segment"
    \\[[buses]]
    \\id="owned-stream-music-bus"
    \\layout="mono"
    \\channel_mask=4
    \\[[tempos]]
    \\id="owned-stream-tempo"
    \\ppq=960
    \\spans={first=0,count=1}
    \\loop_present=true
    \\loop_start_tick=0
    \\loop_end_tick=15360
    \\[[tempo_spans]]
    \\id="owned-stream-steady"
    \\end_tick=15360
    \\start_milli_bpm=120000
    \\end_milli_bpm=120000
    \\numerator=4
    \\denominator=4
    \\[[sounds]]
    \\id="owned-stream-0"
    \\source="owned-stream-0.wav"
    \\layout="mono"
    \\channels=1
    \\channel_mask=4
    \\[[sounds]]
    \\id="owned-stream-1"
    \\source="owned-stream-1.wav"
    \\layout="mono"
    \\channels=1
    \\channel_mask=4
    \\[[sounds]]
    \\id="owned-stream-2"
    \\source="owned-stream-2.wav"
    \\layout="mono"
    \\channels=1
    \\channel_mask=4
    \\[[sounds]]
    \\id="owned-stream-3"
    \\source="owned-stream-3.wav"
    \\layout="mono"
    \\channels=1
    \\channel_mask=4
    \\[[states]]
    \\id="owned-stream-state"
    \\theme="owned-stream-theme"
    \\selector="owned-stream-selector"
    \\[[selectors]]
    \\id="owned-stream-selector"
    \\kind="fixed"
    \\candidates={first=0,count=1}
    \\[[candidates]]
    \\id="owned-stream-choice"
    \\segment="owned-stream-segment"
    \\[[segments]]
    \\id="owned-stream-segment"
    \\theme="owned-stream-theme"
    \\tempo="owned-stream-tempo"
    \\storage="streaming"
    \\layers={first=0,count=4}
    \\cues={first=0,count=2}
    \\loop_start=0
    \\loop_end=384000
    \\[[layers]]
    \\id="owned-stream-layer-0"
    \\segment="owned-stream-segment"
    \\sound="owned-stream-0"
    \\bus="owned-stream-music-bus"
    \\gain_db=0
    \\required=true
    \\[[layers]]
    \\id="owned-stream-layer-1"
    \\segment="owned-stream-segment"
    \\sound="owned-stream-1"
    \\bus="owned-stream-music-bus"
    \\gain_db=0
    \\required=true
    \\[[layers]]
    \\id="owned-stream-layer-2"
    \\segment="owned-stream-segment"
    \\sound="owned-stream-2"
    \\bus="owned-stream-music-bus"
    \\gain_db=0
    \\required=true
    \\[[layers]]
    \\id="owned-stream-layer-3"
    \\segment="owned-stream-segment"
    \\sound="owned-stream-3"
    \\bus="owned-stream-music-bus"
    \\gain_db=0
    \\required=true
    \\[[cues]]
    \\id="owned-stream-entry"
    \\segment="owned-stream-segment"
    \\kind="entry"
    \\tick=0
    \\[[cues]]
    \\id="owned-stream-exit"
    \\segment="owned-stream-segment"
    \\kind="exit"
    \\tick=15360
;

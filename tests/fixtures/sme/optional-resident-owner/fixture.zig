//! Source-authored, resident-only two-layer fixture. No Runtime state writes.
//! Real parse/media/tempo/selection/bus/curve/logic passes and bank roundtrip.
//! Candidate only: compilation and public optional-owner tests are pending.
const std = @import("std");
const audio = @import("bugu_audio");
pub const rt = audio.runtime;
pub const music = audio.music;
const bank = @import("sme-bank");
const compiler = @import("sme-compiler");
const media = @import("sme-media-pipeline");
const curves = @import("sme-layer-curve-fixture");
const gain_fixture = @import("sme-runtime-layer-gain-fixture");
const voice = rt.virtual_voice;

pub const sample_rate: u32 = 48_000;
pub const source_frames: u32 = 24_576;
pub const segment_frames: u32 = 24_576;
pub const quantum: u32 = 64;
pub const ramp_frames: u64 = 32;
pub const tolerance: f32 = 0.00001;
pub const restart_separation: f32 = 0.0001;
pub const max_main_rounds: usize = 128;
pub const stage_rounds = .{ .start_and_high = 24, .virtualize = 32, .virtual_gain = 16, .virtual_witness = 4, .realize = 32 };
pub const request_values = [_]f32{ 1, 0, 0.001, 1 };
pub const parameter = gain_fixture.parameter;
pub const state = gain_fixture.state;
pub const required_layer = music.LayerId.fromName("layer") catch unreachable;
pub const optional_layer = music.LayerId.fromName("optional-layer") catch unreachable;

pub fn bindings() [1]music.MusicLayerGainBindingV1 {
    return .{.{ .layer = optional_layer, .parameter = parameter, .ramps = .{ .attack = .{ .frames = ramp_frames }, .release = .{ .frames = ramp_frames } } }};
}

pub const Built = struct {
    allocator: std.mem.Allocator,
    bytes: []u8,
    platform: bank.schema.Platform,
    profile: voice.VoiceCapacityProfile,
    content_hash: [32]u8,
    source_reads: [2]usize,
    pub fn deinit(self: *Built) void {
        self.allocator.free(self.bytes);
        self.* = undefined;
    }
};

fn replaceOne(a: std.mem.Allocator, input: []const u8, from: []const u8, to: []const u8) ![]u8 {
    if (std.mem.count(u8, input, from) != 1) return error.FixtureSourceChanged;
    return std.mem.replaceOwned(u8, a, input, from, to);
}

/// Integer stimulus is independent of the mixer; no decoded/actual PCM is used
/// to infer gain or cursor. The optional source is nonperiodic over this capture.
pub fn sourcePcm16(optional: bool, frame: u64) !i16 {
    if (frame >= source_frames) return error.FixtureFrameOutOfRange;
    return if (optional) @intCast(1024 + frame / 2) else 2048;
}

/// Stable windows ONLY: caller proves actual ramp completion, initial group
/// envelope completion, and absence of stop/release before invoking this oracle.
/// Mono music maps to stereo at equal-power gain. Both channels have this value.
pub fn expectedStereo(frame: u64, entry_frame: u64, optional_gain: f32, virtual: bool) !f32 {
    if (frame < entry_frame or !std.math.isFinite(optional_gain)) return error.FixtureFrameOutOfRange;
    const cursor = frame - entry_frame;
    const base: f64 = @as(f64, @floatFromInt(try sourcePcm16(false, cursor))) / 32768.0;
    const extra: f64 = if (virtual) 0 else @as(f64, @floatFromInt(try sourcePcm16(true, cursor))) / 32768.0 * @as(f64, optional_gain);
    return @floatCast((base + extra) * @sqrt(@as(f64, 0.5)));
}

fn writeInt(comptime T: type, out: []u8, offset: usize, value: T) void {
    std.mem.writeInt(T, out[offset..][0..@sizeOf(T)], value, .little);
}
fn makeWav(a: std.mem.Allocator, optional: bool) std.mem.Allocator.Error![]u8 {
    // WAVE_FORMAT_EXTENSIBLE mono/front-center; genuine PCM16 import, not a
    // constructed runtime Sample or a replacement of already compiled bytes.
    const size: usize = 68 + @as(usize, source_frames) * 2;
    const out = try a.alloc(u8, size);
    @memset(out, 0);
    @memcpy(out[0..4], "RIFF");
    writeInt(u32, out, 4, @intCast(size - 8));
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
    writeInt(u32, out, 40, rt.channel_layout.mono.mask);
    writeInt(u16, out, 44, 1);
    @memcpy(out[46..60], &[_]u8{ 0, 0, 0, 0, 0x10, 0, 0x80, 0, 0, 0xaa, 0, 0x38, 0x9b, 0x71 });
    @memcpy(out[60..64], "data");
    writeInt(u32, out, 64, @intCast(size - 68));
    for (0..source_frames) |frame| {
        const value: i16 = if (optional) @intCast(1024 + frame / 2) else 2048;
        writeInt(i16, out, 68 + frame * 2, value);
    }
    return out;
}
const Sources = struct {
    reads: [2]usize = .{ 0, 0 },
    fn read(context: *anyopaque, a: std.mem.Allocator, input: compiler.SoundSource, limit: usize) media.Error![]u8 {
        const self: *Sources = @ptrCast(@alignCast(context));
        const index: usize = if (std.mem.eql(u8, input.path, "curve-stem.wav")) 0 else if (std.mem.eql(u8, input.path, "optional-stem.wav")) 1 else return error.SourceReadFailed;
        if (68 + @as(usize, source_frames) * 2 > limit) return error.ResourceLimitExceeded;
        self.reads[index] += 1;
        return makeWav(a, index == 1);
    }
};

pub fn build(a: std.mem.Allocator) !Built {
    return buildVariant(a, false, false);
}
pub fn buildDifferentPlatform(a: std.mem.Allocator) !Built {
    return buildVariant(a, true, false);
}
/// Same complete authored source and string table, compiled normally. Only
/// the second layer's authored optional/gain-binding properties differ.
pub fn buildPlain(a: std.mem.Allocator) !Built {
    return buildVariant(a, false, true);
}
pub fn buildPlainDifferentPlatform(a: std.mem.Allocator) !Built {
    return buildVariant(a, true, true);
}
fn buildVariant(a: std.mem.Allocator, different_platform: bool, plain: bool) !Built {
    const declared = try replaceOne(a, curves.project, "\"bus\",\"curves\"", "\"bus\",\"curves\",\"logic\"");
    defer a.free(declared);
    const expanded = try replaceOne(a, declared, "layers={first=0,count=1}", "layers={first=0,count=2}");
    defer a.free(expanded);
    const base_only = try replaceOne(a, expanded, "gain_curve=\"gain-db\"\n", "");
    defer a.free(base_only);
    const longer_tempo = try replaceOne(a, base_only, "end_tick=800\n", "end_tick=8192\n");
    defer a.free(longer_tempo);
    const longer_exit = try replaceOne(a, longer_tempo, "tick=800\n", "tick=8192\n");
    defer a.free(longer_exit);
    var text: std.Io.Writer.Allocating = .init(a);
    defer text.deinit();
    try text.writer.writeAll(longer_exit);
    try text.writer.writeAll(gain_fixture.logic_source);
    try text.writer.writeAll(
        \\[[sounds]]
        \\id="optional-stem"
        \\source="optional-stem.wav"
        \\[[layers]]
        \\id="optional-layer"
        \\segment="segment"
        \\sound="optional-stem"
        \\bus="master"
        \\gain_curve="gain-db"
        \\[[parameters]]
        \\id="gain-driver"
        \\minimum=0
        \\maximum=1
        \\initial=1
        \\attack_frames=0
        \\release_frames=0
        \\
    );
    var ast = try compiler.parse(a, text.written());
    defer ast.deinit();
    if (ast.tables.layers.len != 2 or ast.tables.sounds.len != 2 or ast.tables.platforms.len != 1 or ast.tables.curve_points.len != 5) return error.FixtureSourceChanged;
    // Authored AST before ANY pass; preserve stable IDs and every original
    // compiler guard. No default MusicRuntime optional admission is relaxed.
    const layers = @constCast(ast.tables.layers);
    layers[0].required = 1;
    layers[0].gain_db = 0;
    layers[1].required = if (plain) 1 else 0;
    if (plain) layers[1].gain_curve = bank.schema.none;
    layers[1].gain_db = 0;
    layers[1].drop_rank = 1;
    @constCast(ast.tables.curve_points)[0].value = 0;
    @constCast(ast.tables.curve_points)[1].value = 0.125;
    @constCast(ast.tables.curve_points)[2].value = 0.25;
    const platform = &@constCast(ast.tables.platforms)[ast.metadata.profile];
    if (different_platform) platform.max_grid_entries -= 1; // authored limit, before hash/passes
    platform.profile_hash = voice.platformHash(platform.*);
    const actual_platform = platform.*;
    const profile: voice.VoiceCapacityProfile = .{
        .platform_id = actual_platform.key.id,
        .platform_hash = actual_platform.profile_hash,
        .segment_resident_limit_bytes = actual_platform.resident_limit_bytes,
        .max_real_voices = 2,
        .max_virtual_voices = 1,
        .max_stingers = 0,
        .audibility_window_frames = 16,
        .minimum_hold_frames = 32,
        .release_frames = 8,
        .realize_lead_frames = 128,
    };
    _ = try voice.admitWithPlatform(actual_platform, profile);
    var sources: Sources = .{};
    var pipeline: media.Pipeline = .{ .resolver = .{ .context = &sources, .read = Sources.read } };
    var registry = try curves.registry(&pipeline);
    try @import("sme-logic-compiler").install(&registry);
    var produced = try registry.compileAST(a, &ast);
    defer produced.deinit();
    const bytes = try bank.build(a, produced.ir);
    errdefer a.free(bytes);
    var decoded = try bank.MusicBank.load(a, bytes);
    defer decoded.deinit();
    const roundtrip = decoded.tables.platforms[decoded.metadata.profile];
    if (!std.meta.eql(actual_platform, roundtrip)) return error.FixturePlatformChanged;
    _ = try voice.admitWithPlatform(roundtrip, profile);
    if (decoded.tables.layers.len != 2 or decoded.tables.layers[0].required != 1 or decoded.tables.layers[1].required != @as(u8, if (plain) 1 else 0) or decoded.tables.layers[0].key.id != required_layer.value() or decoded.tables.layers[1].key.id != optional_layer.value()) return error.FixtureSourceChanged;
    if (decoded.tables.layers[0].gain_curve != bank.schema.none) return error.FixtureSourceChanged;
    if (plain) {
        if (decoded.tables.layers[1].gain_curve != bank.schema.none) return error.FixtureSourceChanged;
    } else if (decoded.tables.layers[1].gain_curve == bank.schema.none) return error.FixtureSourceChanged;
    if (decoded.tables.segments.len != 1 or decoded.tables.segments[0].frames != segment_frames) return error.FixtureSourceChanged;
    if (decoded.tables.segments[0].loop_start != 0 or decoded.tables.segments[0].loop_end != segment_frames) return error.FixtureSourceChanged;
    for (decoded.tables.sounds) |sound| if (sound.storage != .resident or sound.frames != source_frames) return error.FixtureSourceChanged;
    if (sources.reads[0] == 0 or sources.reads[1] == 0) return error.FixtureSourceChanged;
    return .{ .allocator = a, .bytes = bytes, .platform = roundtrip, .profile = profile, .content_hash = decoded.content_hash, .source_reads = sources.reads };
}

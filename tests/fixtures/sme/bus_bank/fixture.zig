//! TASK013 graph fixture derived from TASK026-A original source-media fixture.
//! CC0-1.0; uncommitted upstream source lineage is recorded in graph-bank evidence.
//!
//! Five short mono PCM16 WAV files are generated in memory, imported by the
//! genuine TASK010 media pipeline, and composed with the real TASK007/008/009
//! producers before the normal TASK003 builder and loader are called. This
//! module contains no runtime, plan, scheduler, or scenario-dependent output.
//!
//! The normal compiler Registry invokes every required real producer, including
//! source-bound static bus validation/emission, before serialization.
//! The third, unselected segment gives the SFX sound the media ownership that
//! TASK010 requires; only calm and active participate in music selection.
//! The current v1 schema requires a nonempty fills table with transitions. One
//! unused zero-step source route satisfies that rule; all actual paths explicitly
//! remain direct (fill=none), and this fixture exercises no runtime fill support.
const std = @import("std");
const bank = @import("sme-bank");
const s = bank.schema;
const compiler = @import("sme-compiler");
const media = @import("sme-media-pipeline");
const tempo = @import("sme-tempo");
const selection = @import("sme-selection-compiler");
const transitions = @import("sme-transition-compiler");
const buses = @import("sme-bus-graph-compiler");
const ch = @import("sme-channels");

pub const sample_rate: u32 = 48_000;
pub const milli_bpm: u32 = 600_000;
pub const ppq: u16 = 960;
pub const bar_ticks: u64 = ppq;
pub const bar_frames: u64 = 4_800;
pub const segment_frames: u64 = bar_frames;
pub const sfx_frames: u64 = bar_frames;
pub const generation: u64 = 26;
pub const music_stems: usize = 2;
pub const sound_count: usize = 5;
pub const resident_limit_bytes: u64 = 1_048_576;

pub const state_calm = s.music.MusicStateId.fromName("early-calm") catch unreachable;
pub const state_active = s.music.MusicStateId.fromName("early-active") catch unreachable;
pub const segment_calm = s.music.SegmentId.fromName("early-calm-segment") catch unreachable;
pub const segment_active = s.music.SegmentId.fromName("early-active-segment") catch unreachable;
pub const segment_sfx = s.music.SegmentId.fromName("early-sfx-asset") catch unreachable;
pub const state_calm_index: u32 = 0;
pub const state_active_index: u32 = 1;
pub const segment_calm_index: u32 = 0;
pub const segment_active_index: u32 = 1;
pub const segment_sfx_index: u32 = 2;
pub const sound_calm_a_index: u32 = 0;
pub const sound_calm_b_index: u32 = 1;
pub const sound_active_a_index: u32 = 2;
pub const sound_active_b_index: u32 = 3;
pub const sound_sfx_index: u32 = 4;
pub const sound_calm_a = s.music.hashName("early-calm-a") catch unreachable;
pub const sound_calm_b = s.music.hashName("early-calm-b") catch unreachable;
pub const sound_active_a = s.music.hashName("early-active-a") catch unreachable;
pub const sound_active_b = s.music.hashName("early-active-b") catch unreachable;
pub const sound_sfx = s.music.hashName("early-sfx") catch unreachable;
pub const sound_ids = [_]u64{ sound_calm_a, sound_calm_b, sound_active_a, sound_active_b, sound_sfx };
pub const calm_entry_index: u32 = 0;
pub const calm_exit_index: u32 = 1;
pub const active_entry_index: u32 = 2;
pub const active_exit_index: u32 = 3;

/// Source-wave definitions, independent of callback partition or music request.
/// A pulse has four positive then four negative samples, so every source has
/// exact zero DC. Distinct periods/onsets/amplitudes expose individual stems
/// even after mono summation. All periods exactly divide the one-bar loop.
pub const Pulse = struct { period: u32, onset: u32, amplitude: i16 };
pub const pulse_half_width: u32 = 4;
pub const pulses = [_]Pulse{
    .{ .period = 480, .onset = 0, .amplitude = 2_048 },
    .{ .period = 600, .onset = 24, .amplitude = 4_096 },
    .{ .period = 300, .onset = 0, .amplitude = 4_096 },
    .{ .period = 400, .onset = 40, .amplitude = 6_144 },
    .{ .period = 96, .onset = 0, .amplitude = 8_192 },
};
const source_paths = [_][]const u8{ "calm-a.wav", "calm-b.wav", "active-a.wav", "active-b.wav", "sfx.wav" };
const wav_bytes: usize = 44 + @as(usize, segment_frames) * 2;

fn writeInt(comptime T: type, out: []u8, offset: usize, value: T) void {
    std.mem.writeInt(T, out[offset..][0..@sizeOf(T)], value, .little);
}
fn makeWav(allocator: std.mem.Allocator, pulse: Pulse, layout: ch.ChannelLayout) ![]u8 {
    const size = 68 + @as(usize, segment_frames) * layout.count * 2;
    const out = try allocator.alloc(u8, size);
    @memset(out, 0);
    @memcpy(out[0..4], "RIFF");
    writeInt(u32, out, 4, @intCast(size - 8));
    @memcpy(out[8..16], "WAVEfmt ");
    writeInt(u32, out, 16, 40);
    writeInt(u16, out, 20, 0xfffe);
    writeInt(u16, out, 22, layout.count);
    writeInt(u32, out, 24, sample_rate);
    writeInt(u32, out, 28, sample_rate * layout.count * 2);
    writeInt(u16, out, 32, layout.count * 2);
    writeInt(u16, out, 34, 16);
    writeInt(u16, out, 36, 22);
    writeInt(u16, out, 38, 16);
    writeInt(u32, out, 40, layout.mask);
    writeInt(u16, out, 44, 1);
    @memcpy(out[46..60], &[_]u8{ 0, 0, 0, 0, 0x10, 0, 0x80, 0, 0, 0xaa, 0, 0x38, 0x9b, 0x71 });
    @memcpy(out[60..64], "data");
    writeInt(u32, out, 64, @intCast(size - 68));
    for (0..@as(usize, segment_frames)) |frame| for (0..layout.count) |channel| {
        writeInt(i16, out, 68 + (frame * layout.count + channel) * 2, pcm16(pulse, frame, channel));
    };
    return out;
}
pub fn pcm16(pulse: Pulse, frame: usize, channel: usize) i16 {
    const phase = frame % pulse.period;
    const amplitude = @divTrunc(pulse.amplitude, @as(i16, @intCast(channel + 1)));
    return if (phase < pulse.onset or phase >= pulse.onset + 2 * pulse_half_width) 0 else if (phase < pulse.onset + pulse_half_width) amplitude else -amplitude;
}
const Sources = struct {
    reads: usize = 0,
    layout: ch.ChannelLayout = ch.mono,
    fn read(context: *anyopaque, allocator: std.mem.Allocator, input: compiler.SoundSource, limit: usize) media.Error![]u8 {
        const self: *Sources = @ptrCast(@alignCast(context));
        if (68 + @as(usize, segment_frames) * self.layout.count * 2 > limit) return error.ResourceLimitExceeded;
        for (source_paths, pulses) |path, pulse| if (std.mem.eql(u8, input.path, path)) {
            self.reads += 1;
            return makeWav(allocator, pulse, self.layout);
        };
        return error.SourceReadFailed;
    }
};

/// Caller owns the returned normal compiled bank bytes. Every call executes
/// actual import, quality measurement, domain production, serialization and
/// normal loader admission; there is no cached/prebuilt-bank fallback.
pub fn build(allocator: std.mem.Allocator) ![]u8 {
    const bytes = try buildSource(allocator, source);
    errdefer allocator.free(bytes);
    var loaded = try bank.MusicBank.load(allocator, bytes);
    defer loaded.deinit();
    try verify(&loaded);
    return bytes;
}

/// Compile authored variants against these same real WAV sources through the
/// complete normal Registry path. Useful for public capability rejection tests;
/// unlike build(), this does not enforce the fixed direct-transition fixture.
pub fn buildSource(allocator: std.mem.Allocator, source_text: []const u8) ![]u8 {
    return buildLayoutSource(allocator, source_text, ch.mono);
}
pub fn buildLayoutSource(allocator: std.mem.Allocator, source_text: []const u8, layout: ch.ChannelLayout) ![]u8 {
    var sources: Sources = .{ .layout = layout };
    var pipeline: media.Pipeline = .{ .resolver = .{ .context = &sources, .read = Sources.read } };
    var registry: compiler.Registry = .{};
    try registry.registerMediaProviderContext(pipeline.provider());
    try tempo.install(&registry);
    try selection.install(&registry);
    try transitions.install(&registry);
    try buses.install(&registry);
    var compiled = try registry.buildSource(allocator, source_text);
    errdefer compiled.deinit();
    const bytes = compiled.bytes;
    var loaded = try bank.MusicBank.load(allocator, bytes);
    defer loaded.deinit();
    allocator.free(compiled.report.storage_decisions);
    return bytes;
}

pub fn rejectMissingGraphPass(allocator: std.mem.Allocator, source_text: []const u8) !void {
    var sources: Sources = .{};
    var pipeline: media.Pipeline = .{ .resolver = .{ .context = &sources, .read = Sources.read } };
    var registry: compiler.Registry = .{};
    try registry.registerMediaProviderContext(pipeline.provider());
    try tempo.install(&registry);
    try selection.install(&registry);
    try transitions.install(&registry);
    try buses.install(&registry);
    registry.passes[@intFromEnum(compiler.Pass.bus_graph)] = null;
    var compiled = try registry.buildSource(allocator, source_text);
    compiled.deinit();
}

/// Fixture-contract assertions over the actual normal loader output. These
/// do not construct or validate runtime plans and do not qualify the loader.
pub fn verify(loaded: *const bank.MusicBank) !void {
    const t = loaded.tables;
    if (loaded.metadata.generation != generation or loaded.metadata.initial_state != state_calm_index or t.states.len != 2 or t.segments.len != 3 or t.sounds.len != sound_count or t.layers.len != 5 or t.transitions.len != 2 or t.transition_paths.len != 2 or t.fills.len != 1 or t.fill_steps.len != 0) return error.InvalidFixtureMedia;
    if (t.states[0].key.id != state_calm.value() or t.states[1].key.id != state_active.value()) return error.InvalidFixtureMedia;
    for (t.sounds, sound_ids) |sound, id| {
        if (sound.key.id != id or sound.storage != .resident or sound.frames != segment_frames or sound.channels != 1 or sound.layout != .mono or sound.channel_mask != 4 or t.codecs[sound.codec].kind != .pcm_f32le or sound.blob_length != segment_frames * 4) return error.InvalidFixtureMedia;
        const report = t.import_reports[sound.import_report];
        if (report.source_format != .wav_integer or report.source_sample_rate != sample_rate or report.source_frames != segment_frames or report.bypass != 1) return error.InvalidFixtureMedia;
    }
    for (t.segments[0..2]) |segment| if (segment.layers.count != music_stems or segment.frames != segment_frames or segment.loop_start != 0 or segment.loop_end != bar_frames or segment.decoded_bytes != segment_frames * 4 * music_stems) return error.InvalidFixtureMedia;
    if (t.fills[0].steps.count != 0) return error.InvalidFixtureMedia;
    for (t.transition_paths) |path| if (path.fill != s.none) return error.InvalidFixtureMedia;
    for (t.transitions) |rule| if (rule.sync != .next_bar or rule.fill != s.none or rule.paths.count != 1 or rule.overlap_frames != 0) return error.InvalidFixtureMedia;
    if (t.tempos.len != 1 or t.tempos[0].total_frames != bar_frames or t.tempos[0].total_ticks != bar_ticks or t.tempos[0].loop_present != 1 or t.tempos[0].loop_start_tick != 0 or t.tempos[0].loop_end_tick != bar_ticks or t.tempo_spans[0].start_milli_bpm != milli_bpm or t.tempo_spans[0].numerator != 1 or t.tempo_spans[0].denominator != 4 or t.cues[calm_entry_index].frame != 0 or t.cues[active_entry_index].frame != 0 or t.cues[calm_exit_index].frame != bar_frames or t.cues[active_exit_index].frame != bar_frames) return error.InvalidFixtureMedia;
}

pub const source =
    \\schema="bugu.music.source/v1"
    \\generation=26
    \\initial_state="early-calm"
    \\profile="early-resident"
    \\required_capabilities=["core","tempo","selection","transitions","bus"]
    \\[[platforms]]
    \\id="early-resident"
    \\resident_limit_bytes=1048576
    \\profile_hash="2626262626262626262626262626262626262626262626262626262626262626"
    \\[[sounds]]
    \\id="early-calm-a"
    \\source="calm-a.wav"
    \\[[sounds]]
    \\id="early-calm-b"
    \\source="calm-b.wav"
    \\[[sounds]]
    \\id="early-active-a"
    \\source="active-a.wav"
    \\[[sounds]]
    \\id="early-active-b"
    \\source="active-b.wav"
    \\[[sounds]]
    \\id="early-sfx"
    \\source="sfx.wav"
    \\[[themes]]
    \\id="early-theme"
    \\initial_segment="early-calm-segment"
    \\[[states]]
    \\id="early-calm"
    \\theme="early-theme"
    \\selector="early-calm-selector"
    \\[[states]]
    \\id="early-active"
    \\theme="early-theme"
    \\selector="early-active-selector"
    \\[[selectors]]
    \\id="early-calm-selector"
    \\candidates={first=0,count=1}
    \\[[selectors]]
    \\id="early-active-selector"
    \\candidates={first=1,count=1}
    \\[[candidates]]
    \\id="early-calm-candidate"
    \\segment="early-calm-segment"
    \\[[candidates]]
    \\id="early-active-candidate"
    \\segment="early-active-segment"
    \\[[buses]]
    \\id="early-mono"
    \\layout="mono"
    \\channel_mask=4
    \\[[tempos]]
    \\id="early-clock"
    \\ppq=960
    \\spans={first=0,count=1}
    \\loop_present=true
    \\loop_start_tick=0
    \\loop_end_tick=960
    \\[[tempo_spans]]
    \\id="early-constant"
    \\end_tick=960
    \\start_milli_bpm=600000
    \\end_milli_bpm=600000
    \\numerator=1
    \\denominator=4
    \\[[segments]]
    \\id="early-calm-segment"
    \\theme="early-theme"
    \\tempo="early-clock"
    \\storage="resident"
    \\layers={first=0,count=2}
    \\cues={first=0,count=2}
    \\[[segments]]
    \\id="early-active-segment"
    \\theme="early-theme"
    \\tempo="early-clock"
    \\storage="resident"
    \\layers={first=2,count=2}
    \\cues={first=2,count=2}
    \\[[segments]]
    \\id="early-sfx-asset"
    \\theme="early-theme"
    \\tempo="early-clock"
    \\storage="resident"
    \\layers={first=4,count=1}
    \\cues={first=4,count=1}
    \\[[layers]]
    \\id="early-calm-a-layer"
    \\segment="early-calm-segment"
    \\sound="early-calm-a"
    \\bus="early-mono"
    \\[[layers]]
    \\id="early-calm-b-layer"
    \\segment="early-calm-segment"
    \\sound="early-calm-b"
    \\bus="early-mono"
    \\[[layers]]
    \\id="early-active-a-layer"
    \\segment="early-active-segment"
    \\sound="early-active-a"
    \\bus="early-mono"
    \\[[layers]]
    \\id="early-active-b-layer"
    \\segment="early-active-segment"
    \\sound="early-active-b"
    \\bus="early-mono"
    \\[[layers]]
    \\id="early-sfx-layer"
    \\segment="early-sfx-asset"
    \\sound="early-sfx"
    \\bus="early-mono"
    \\[[cues]]
    \\id="early-calm-entry"
    \\segment="early-calm-segment"
    \\kind="entry"
    \\tick=0
    \\[[cues]]
    \\id="early-calm-exit"
    \\segment="early-calm-segment"
    \\kind="exit"
    \\tick=960
    \\[[cues]]
    \\id="early-active-entry"
    \\segment="early-active-segment"
    \\kind="entry"
    \\tick=0
    \\[[cues]]
    \\id="early-active-exit"
    \\segment="early-active-segment"
    \\kind="exit"
    \\tick=960
    \\[[cues]]
    \\id="early-sfx-entry"
    \\segment="early-sfx-asset"
    \\kind="entry"
    \\tick=0
    \\[[fills]]
    \\id="early-unused-zero-step"
    \\source_exit="early-calm-exit"
    \\target_entry="early-active-entry"
    \\steps={first=0,count=0}
    \\[[transitions]]
    \\id="early-to-active"
    \\from="early-calm"
    \\to="early-active"
    \\selector="early-active-selector"
    \\source_exit="early-calm-exit"
    \\target_entry="early-active-entry"
    \\sync="next_bar"
    \\fallback="next_boundary"
    \\compatibility=24
    \\paths={first=0,count=1}
    \\[[transitions]]
    \\id="early-to-calm"
    \\from="early-active"
    \\to="early-calm"
    \\selector="early-calm-selector"
    \\source_exit="early-active-exit"
    \\target_entry="early-calm-entry"
    \\sync="next_bar"
    \\fallback="next_boundary"
    \\compatibility=24
    \\paths={first=1,count=1}
    \\[[transition_paths]]
    \\id="early-path-active"
    \\transition="early-to-active"
    \\source_exit="early-calm-exit"
    \\target_entry="early-active-entry"
    \\[[transition_paths]]
    \\id="early-path-calm"
    \\transition="early-to-calm"
    \\source_exit="early-active-exit"
    \\target_entry="early-calm-entry"
    \\
;

pub const Mode = enum { impulse, compressor };
fn append(a: std.mem.Allocator, list: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) !void {
    const text = try std.fmt.allocPrint(a, fmt, args);
    defer a.free(text);
    try list.appendSlice(a, text);
}
pub fn graphSource(allocator: std.mem.Allocator, layout: ch.ChannelLayout, mode: Mode) ![]u8 {
    const caps = try std.mem.replaceOwned(u8, allocator, source, "\"transitions\",\"bus\"", "\"transitions\",\"bus\",\"bus_graph\",\"multichannel\"");
    defer allocator.free(caps);
    const layout_text = try std.fmt.allocPrint(allocator, "layout=\"{s}\"\nchannel_mask={d}", .{ @tagName(layout.kind), layout.mask });
    defer allocator.free(layout_text);
    const bus_base = try std.mem.replaceOwned(u8, allocator, caps, "layout=\"mono\"\nchannel_mask=4", layout_text);
    defer allocator.free(bus_base);
    const sound_header = try std.fmt.allocPrint(allocator, "[[sounds]]\n{s}\nchannels={d}", .{ layout_text, layout.count });
    defer allocator.free(sound_header);
    const base = try std.mem.replaceOwned(u8, allocator, bus_base, "[[sounds]]", sound_header);
    defer allocator.free(base);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, base);
    inline for (.{ "output", "wet", "dialogue", "alternate" }) |name| try append(allocator, &out, "\n[[buses]]\nid=\"{s}\"\n{s}\n", .{ name, layout_text });
    try out.appendSlice(allocator,
        \\[[graph_configs]]
        \\id="graph"
        \\platform="early-resident"
        \\output_bus="output"
        \\music_bus="early-mono"
        \\sfx_bus="dialogue"
        \\legacy_music_bus="early-mono"
        \\legacy_master_bus="output"
        \\reverb_bus="wet"
        \\max_latency_frames=64
        \\max_state_bytes=1048576
        \\[[graph_nodes]]
        \\id="music-node"
        \\bus="early-mono"
        \\meter_window_frames=8
        \\effects={first=0,count=3}
        \\[[graph_nodes]]
        \\id="output-node"
        \\bus="output"
        \\meter_window_frames=8
        \\[[graph_nodes]]
        \\id="wet-node"
        \\bus="wet"
        \\effects={first=3,count=1}
        \\[[graph_nodes]]
        \\id="dialogue-node"
        \\bus="dialogue"
        \\[[graph_nodes]]
        \\id="alternate-node"
        \\bus="alternate"
        \\effects={first=4,count=1}
        \\[[graph_effects]]
        \\id="gain"
        \\kind="gain"
        \\gain=1
        \\[[graph_effects]]
        \\id="lowpass"
        \\kind="lowpass"
        \\cutoff_hz=20000
        \\bypass=true
        \\[[graph_effects]]
        \\id="compressor"
        \\kind="compressor"
        \\detector_bus="dialogue"
        \\preset="dialogue-preset"
        \\
    );
    try append(allocator, &out, "bypass={s}\n", .{if (mode == .impulse) "true" else "false"});
    try out.appendSlice(allocator,
        \\[[graph_effects]]
        \\id="delay"
        \\kind="delay"
        \\delay_frames=5
        \\[[graph_effects]]
        \\id="alternate-delay"
        \\kind="delay"
        \\delay_frames=7
        \\[[graph_presets]]
        \\id="dialogue-preset"
        \\preset_id=130
        \\detector_mode="peak"
        \\threshold_dbfs=-24
        \\ratio=4
        \\knee_db=0
        \\rms_window_frames=1
        \\peak_window_frames=1
        \\meter_window_frames=8
        \\attack_frames=0
        \\hold_frames=0
        \\release_frames=0
        \\lookahead_frames=3
        \\makeup_db=0
        \\signal_cap_db=24
        \\automation_cap_db=12
        \\combined_cap_db=36
        \\weights=[1,0,0,0,0,0,0,0]
        \\[[graph_edges]]
        \\id="dry"
        \\source="early-mono"
        \\destination="output"
        \\[[graph_edges]]
        \\id="send"
        \\source="early-mono"
        \\destination="wet"
        \\gain=0.5
        \\route_group=7
        \\[[graph_edges]]
        \\id="return"
        \\source="wet"
        \\destination="output"
        \\[[graph_edges]]
        \\id="alternate-send"
        \\source="early-mono"
        \\destination="alternate"
        \\gain=0.25
        \\route_group=7
        \\route_selected=false
        \\[[graph_edges]]
        \\id="alternate-return"
        \\source="alternate"
        \\destination="output"
        \\
    );
    inline for (.{ "bus_gain", "bus_mute", "channel_gain" }) |kind| try append(allocator, &out, "[[graph_targets]]\nid=\"{s}\"\nkind=\"{s}\"\nbus=\"early-mono\"\n", .{ kind, kind });
    try out.appendSlice(allocator,
        \\[[graph_targets]]
        \\id="send_gain"
        \\kind="send_gain"
        \\edge="send"
        \\[[graph_targets]]
        \\id="prepared_route"
        \\kind="prepared_route"
        \\edge="alternate-send"
        \\[[graph_targets]]
        \\id="effect_gain"
        \\kind="effect_gain"
        \\effect="gain"
        \\[[graph_targets]]
        \\id="lowpass_hz"
        \\kind="lowpass_hz"
        \\effect="lowpass"
        \\[[graph_targets]]
        \\id="effect_bypass"
        \\kind="effect_bypass"
        \\effect="lowpass"
        \\
    );
    inline for (.{ "compressor_threshold_dbfs", "compressor_ratio", "compressor_knee_db", "compressor_attack_frames", "compressor_hold_frames", "compressor_release_frames", "compressor_makeup_db" }) |kind| try append(allocator, &out, "[[graph_targets]]\nid=\"{s}\"\nkind=\"{s}\"\neffect=\"compressor\"\n", .{ kind, kind });
    return out.toOwnedSlice(allocator);
}

/// Authored cross-layout matrix is serialized as 64 coefficients. The runtime
/// adapter must consume these exact coefficients rather than choosing a matrix.
pub fn stereoSource(allocator: std.mem.Allocator, input_layout: ch.ChannelLayout) ![]u8 {
    const original = try graphSource(allocator, input_layout, .impulse);
    defer allocator.free(original);
    const base = try std.mem.replaceOwned(u8, allocator, original, "output_bus=\"output\"", "output_bus=\"stereo-output\"");
    defer allocator.free(base);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, base);
    try out.appendSlice(allocator,
        \\[[buses]]
        \\id="stereo-output"
        \\layout="stereo"
        \\channel_mask=3
        \\[[graph_nodes]]
        \\id="stereo-output-node"
        \\bus="stereo-output"
        \\meter_window_frames=8
        \\[[graph_edges]]
        \\id="stereo-matrix-edge"
        \\source="output"
        \\destination="stereo-output"
        \\matrix="authored-stereo"
        \\[[graph_matrices]]
        \\id="authored-stereo"
        \\output_layout="stereo"
        \\
    );
    try append(allocator, &out, "input_layout=\"{s}\"\ncoefficients=[", .{@tagName(input_layout.kind)});
    const m = try ch.Matrix.compile(input_layout, ch.stereo);
    for (m.coefficients, 0..) |row, o| {
        if (o != 0) try out.appendSlice(allocator, ",");
        try out.appendSlice(allocator, "[");
        for (row, 0..) |value, i| {
            if (i != 0) try out.appendSlice(allocator, ",");
            try append(allocator, &out, "{d}", .{value});
        }
        try out.appendSlice(allocator, "]");
    }
    try out.appendSlice(allocator, "]\n");
    return out.toOwnedSlice(allocator);
}

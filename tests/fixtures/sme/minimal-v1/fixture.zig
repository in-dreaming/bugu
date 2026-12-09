//! IR fixture-only. Reports are golden inputs, never a registered production pass.
const std = @import("std");
const bank = @import("sme-bank");
const s = bank.schema;
const quality = @import("sme-audio-quality");
const quality_record = @import("sme-quality-record");
const media_import = @import("sme-import");
pub const writeFixtureSource = @import("source_writer.zig").writeFixtureSource;
pub const source_project = @embedFile("project.toml");
const current_golden_bytes = blk: {
    @setEvalBranchQuota(200000);
    var bytes: [14328]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, @embedFile("minimal-major1-minor1-50tables.hex")) catch @compileError("invalid current bank golden hex");
    break :blk bytes;
};
pub const current_golden_bank = &current_golden_bytes;
pub const golden_bank = @embedFile("minimal-v1.smebank");
pub const media_report = @embedFile("media-report.json");
pub const pcm = @embedFile("silence-mono-48k.f32le");
pub const opus = @embedFile("silence-mono-48k.opus");
pub const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    ir: s.ValidatedIR,
    pub fn deinit(self: *Fixture) void {
        self.arena.deinit();
    }
};
fn digest(bytes: []const u8) s.Hash {
    var result: s.Hash = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &result, .{});
    return result;
}
fn items(a: std.mem.Allocator, comptime T: type, values: []const T) ![]const T {
    return a.dupe(T, values);
}
const names = [_][]const u8{ "resident-silence", "stream-silence", "explore", "intensity", "dialogue", "silence-theme", "resident-segment", "stream-segment", "fixed-selector", "resident-layer", "stream-layer", "self-transition", "tempo", "resident-entry", "resident-exit", "stream-entry", "stream-exit", "fill", "stinger", "true", "gain", "master", "dialogue-bus", "duck", "acoustic", "base" };
fn key(index: u32) s.Named {
    return .{ .id = s.music.hashName(names[index]) catch unreachable, .name = index };
}
pub fn create(allocator: std.mem.Allocator) !Fixture {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    var strings: std.ArrayList(s.String) = .empty;
    var text: std.ArrayList(u8) = .empty;
    for (names) |name| {
        try strings.append(a, .{ .bytes = .{ .first = @intCast(text.items.len), .count = @intCast(name.len) } });
        try text.appendSlice(a, name);
    }
    var blob: std.ArrayList(u8) = .empty;
    try blob.appendSlice(a, pcm);
    try blob.appendSlice(a, opus);
    const pcm_hash = digest(pcm);
    const opus_hash = digest(opus);
    const quality_hash = quality.frozen_policy_hash;
    const profile_hash = try parseHash("7c862c8b3426001de138d734c21222278b8e47503cb6e3d7e187df4fc9639d24");
    const samples = try a.alloc(f32, pcm.len / 4);
    for (samples, 0..) |*sample, i| sample.* = @bitCast(std.mem.readInt(u32, pcm[i * 4 ..][0..4], .little));
    var normalized = try media_import.normalizePcm(a, .{ .samples = samples, .rate_hz = 48_000, .layout = .mono }, .{ .markers = &.{.{ .id = 1, .kind = .cue, .frame = 0 }}, .loop = .{ .start = 0, .end = 960 } });
    defer normalized.deinit();
    const measured = try quality.scan(a, .{ .samples = samples, .layout = .mono, .channel_mask = 4, .source_hash = pcm_hash, .profile_hash = profile_hash, .loop = .{ .start = 0, .end = 960 } }, .{ .require_loop = true });
    const report = try quality_record.fromReport(measured);
    var decoded = try media_import.importOpus(a, opus, .{});
    defer decoded.deinit();
    const encoded_measured = try quality.scan(a, .{ .samples = decoded.samples, .layout = .mono, .channel_mask = 4, .source_hash = pcm_hash, .encoded_hash = opus_hash, .profile_hash = profile_hash, .stage = .decoded_encoded, .loop = .{ .start = 0, .end = 960 } }, .{ .require_loop = true });
    const encoded_report = try quality_record.fromReport(encoded_measured);
    const import_report: s.AudioImportReportV1 = .{
        .source_hash = normalized.report.source_hash,
        .normalized_hash = normalized.report.normalized_hash,
        .source_frames = normalized.report.source_frames,
        .target_frames = normalized.frames,
        .src_algorithm = normalized.report.src_algorithm,
        .src_version = normalized.report.src_version,
        .coefficients_hash = normalized.report.coefficients_hash,
        .bypass = @intFromBool(normalized.report.bypass),
        .loop_present = 1,
        .source_loop_start = normalized.report.source_loop.?.start,
        .source_loop_end = normalized.report.source_loop.?.end,
        .target_loop_start = normalized.loop.?.start,
        .target_loop_end = normalized.loop.?.end,
        .remaps = .{ .count = 3 },
    };
    const t: s.Tables = .{
        .strings = try strings.toOwnedSlice(a),
        .string_data = try text.toOwnedSlice(a),
        .blob = try blob.toOwnedSlice(a),
        .sounds = try items(a, s.Sound, &.{
            .{ .key = key(0), .frames = 960, .blob_length = pcm.len, .audio_hash = pcm_hash, .normalized_hash = pcm_hash },
            .{ .key = key(1), .codec = 1, .import_report = 1, .quality_report = 1, .encoded_quality_report = 2, .frames = 960, .blob_offset = pcm.len, .blob_length = opus.len, .audio_hash = opus_hash, .normalized_hash = pcm_hash, .storage = .streaming, .chunks = .{ .count = 1 }, .seeks = .{ .count = 1 } },
        }),
        .states = try items(a, s.State, &.{.{ .key = key(2) }}),
        .parameters = try items(a, s.Parameter, &.{.{ .key = key(3) }}),
        .contexts = try items(a, s.Context, &.{.{ .key = key(4) }}),
        .themes = try items(a, s.Theme, &.{.{ .key = key(5) }}),
        .segments = try items(a, s.Segment, &.{
            .{ .key = key(6), .frames = 960, .loop_end = 960, .decoded_bytes = 3840, .layers = .{ .count = 1 }, .cues = .{ .count = 2 } },
            .{ .key = key(7), .frames = 960, .loop_end = 960, .decoded_bytes = 3840, .storage = .streaming, .layers = .{ .first = 1, .count = 1 }, .cues = .{ .first = 2, .count = 2 } },
        }),
        .selectors = try items(a, s.Selector, &.{.{ .key = key(8), .candidates = .{ .count = 1 } }}),
        .candidates = try items(a, s.Candidate, &.{.{}}),
        .layers = try items(a, s.Layer, &.{ .{ .key = key(9), .gain_curve = 0 }, .{ .key = key(10), .segment = 1, .sound = 1, .gain_curve = 0 } }),
        .transitions = try items(a, s.Transition, &.{.{ .key = key(11), .source_exit = 1, .target_entry = 0, .fill = 0, .condition = 0 }}),
        .tempos = try items(a, s.Tempo, &.{.{ .key = key(12), .total_ticks = 320, .total_frames = 960, .meters = .{ .count = 1 }, .queries = .{ .count = 1 }, .spans = .{ .count = 1 }, .beats = .{ .count = 1 }, .bars = .{ .count = 1 }, .anchors = .{ .count = 2 } }}),
        .tempo_spans = try items(a, s.TempoSpan, &.{.{ .end_tick = 320, .end_frame = 960, .start_milli_bpm = 1_000_000, .end_milli_bpm = 1_000_000, .groups = .{ .count = 4 } }}),
        .beats = try items(a, s.Grid, &.{.{}}),
        .bars = try items(a, s.Grid, &.{.{}}),
        .anchors = try items(a, s.Anchor, &.{ .{}, .{ .tick = 320, .frame = 960 } }),
        .beat_groups = try a.dupe(u8, &.{ 1, 1, 1, 1 }),
        .tempo_meters = try items(a, s.TempoMeter, &.{.{ .groups = .{ .count = 4 } }}),
        .tempo_queries = try items(a, s.TempoQuery, &.{.{ .end_tick = 320, .step_numerator = 3 }}),
        .cues = try items(a, s.Cue, &.{ .{ .key = key(13), .kind = .entry }, .{ .key = key(14), .kind = .exit, .tick = 320, .frame = 960 }, .{ .key = key(15), .segment = 1, .kind = .fill_entry }, .{ .key = key(16), .segment = 1, .kind = .fill_exit, .tick = 320, .frame = 960 } }),
        .fills = try items(a, s.Fill, &.{.{ .key = key(17), .source_exit = 1, .target_entry = 0, .steps = .{ .count = 1 } }}),
        .fill_steps = try items(a, s.FillStep, &.{.{ .segment = 1, .entry = 2, .exit = 3 }}),
        .stingers = try items(a, s.Stinger, &.{.{ .key = key(18), .duck_preset = 0 }}),
        .logic = try items(a, s.Logic, &.{.{ .key = key(19), .instructions = .{ .count = 2 } }}),
        .instructions = try items(a, s.Instruction, &.{ .{}, .{ .op = .return_bool } }),
        .curves = try items(a, s.Curve, &.{.{ .key = key(20), .points = .{ .count = 2 } }}),
        .curve_points = try items(a, s.CurvePoint, &.{ .{}, .{ .position = 1, .value = 1 } }),
        .buses = try items(a, s.Bus, &.{ .{ .key = key(21), .layout = .mono, .channel_mask = 4 }, .{ .key = key(22), .layout = .mono, .channel_mask = 4, .parent = 0, .sends = .{ .count = 1 } } }),
        .bus_sends = try items(a, s.BusSend, &.{.{}}),
        .sidechains = try items(a, s.Sidechain, &.{.{ .key = key(23), .source_bus = 1 }}),
        .acoustic_profiles = try items(a, s.AcousticProfile, &.{.{ .key = key(24) }}),
        .platforms = try items(a, s.Platform, &.{.{ .key = key(25), .profile_hash = profile_hash }}),
        .codecs = try items(a, s.Codec, &.{ .{}, .{ .kind = .ogg_opus, .pre_skip = 312, .end_trim = 648, .encoder_hash = digest("ffmpeg fixture-generation only") } }),
        .chunks = try items(a, s.Chunk, &.{.{ .sound = 1, .byte_length = opus.len, .frame_count = 960, .hash = opus_hash }}),
        .seeks = try items(a, s.SeekEntryV1, &.{.{ .sound = 1, .page_byte_offset = 127, .granule_position = 1272, .packet_byte_offset = 156, .recovery_byte_offset = 156, .discard_frames = 312, .stream_serial = 0x534d4501 }}),
        .import_policies = try items(a, s.AudioImportPolicyV1, &.{.{ .policy_hash = digest("SME identity import policy fixture v1"), .quality_policy_hash = quality_hash, .src_algorithm = normalized.report.src_algorithm, .src_version = normalized.report.src_version, .coefficients_hash = normalized.report.coefficients_hash }}),
        .import_reports = try items(a, s.AudioImportReportV1, &.{ import_report, import_report }),
        .quality_reports = try items(a, s.AudioQualityReportV1, &.{ report, report, encoded_report }),
        .remaps = try items(a, s.Remap, &.{
            .{ .marker_id = normalized.markers[0].id, .source_frame = normalized.markers[0].source_frame, .target_frame = normalized.markers[0].target_frame },
            .{ .kind = .loop_start, .source_frame = normalized.report.source_loop.?.start, .target_frame = normalized.loop.?.start },
            .{ .kind = .loop_end, .source_frame = normalized.report.source_loop.?.end, .target_frame = normalized.loop.?.end },
        }),
    };
    return .{ .arena = arena, .ir = .{ .metadata = .{}, .tables = t } };
}

fn parseHash(hex: []const u8) !s.Hash {
    var output: s.Hash = undefined;
    _ = try std.fmt.hexToBytes(&output, hex);
    return output;
}

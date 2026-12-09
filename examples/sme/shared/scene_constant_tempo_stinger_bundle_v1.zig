//! Explicit outer package for constant-tempo V3 scenes plus one resident overlay.
//! The inner V3 manifest and its exact five-file inventory remain unchanged.
const std = @import("std");
pub const scene = @import("sme-scene-graph-bundle-v3");
pub const overlay = @import("sme-stinger-overlay-source-v1");
const project = @import("sme-author-project");
pub const schema = "bugu.sme.scene-constant-tempo-stinger-bundle/v1";
pub const profile = "offline_constant_tempo_v3_resident_stinger_v1";
pub const metadata_id = "bugu.stinger-overlay.v1";
pub const filenames = [_][]const u8{ "envelope.json", "project.toml", "overlay.json", "overlay.wav" };
pub const scene_directory = "scene";
pub const max_manifest_bytes: usize = 16 * 1024;
pub const max_project_bytes = project.source_byte_limit;
pub const max_audio_bytes: usize = 44 + overlay.max_frames * 2;
pub const max_frames: u64 = 1_048_576;
pub const Manifest = struct {
    schema: []const u8,
    profile: []const u8,
    bpm: u32,
    project: scene.Payload,
    overlay: scene.Payload,
    audio: scene.Payload,
    scene_manifest: scene.Payload,
    trigger_at_frame: u64,
    max_real_voices: u16,
    max_groups: u16,
    max_stingers: u16,
};
pub const Inputs = struct { envelope: []const u8, project: []const u8, overlay: []const u8, audio: []const u8, scene_manifest: []const u8 };
pub const Verified = struct { definition: overlay.Definition, trigger_at_frame: u64, bpm: u32 };
pub fn parseManifest(a: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(Manifest) {
    if (bytes.len == 0 or bytes.len > max_manifest_bytes) return error.InvalidOverlayEnvelope;
    var tree = try std.json.parseFromSlice(std.json.Value, a, bytes, .{ .duplicate_field_behavior = .@"error" });
    defer tree.deinit();
    if (tree.value != .object) return error.InvalidOverlayEnvelope;
    for ([_][]const u8{ "bpm", "trigger_at_frame", "max_real_voices", "max_groups", "max_stingers" }) |key| {
        const value = tree.value.object.get(key) orelse return error.InvalidOverlayEnvelope;
        if (value != .integer or value.integer < 0) return error.InvalidOverlayEnvelope;
    }
    for ([_][]const u8{ "project", "overlay", "audio", "scene_manifest" }) |key| {
        const value = tree.value.object.get(key) orelse return error.InvalidOverlayEnvelope;
        if (value != .object) return error.InvalidOverlayEnvelope;
        const count = value.object.get("bytes") orelse return error.InvalidOverlayEnvelope;
        if (count != .integer or count.integer <= 0) return error.InvalidOverlayEnvelope;
    }
    var parsed = try std.json.parseFromSlice(Manifest, a, bytes, .{ .allocate = .alloc_always, .ignore_unknown_fields = false, .duplicate_field_behavior = .@"error" });
    errdefer parsed.deinit();
    const m = parsed.value;
    if (!std.mem.eql(u8, m.schema, schema) or !std.mem.eql(u8, m.profile, profile)) return error.UnsupportedOverlayEnvelope;
    _ = scene.wire.constant_tempo.facts(m.bpm) catch return error.UnsupportedOverlayTempo;
    if (m.max_real_voices != 9 or m.max_groups != 3 or m.max_stingers != 1) return error.UnsupportedOverlayBudget;
    if (m.trigger_at_frame == 0 or m.trigger_at_frame % 256 != 0 or m.trigger_at_frame >= max_frames) return error.InvalidOverlayTriggerFrame;
    return parsed;
}
fn payload(value: scene.Payload, name: []const u8, bytes: []const u8, limit: usize) !void {
    if (!std.mem.eql(u8, value.file, name) or bytes.len == 0 or bytes.len > limit or value.bytes != bytes.len or !value.sha256.eql(scene.Hash.of(bytes))) return error.OverlayPayloadMismatch;
}
/// Verifies retained bytes only. IO must use held no-follow regular-file handles.
/// The metadata's decoded string bytes must match overlay.json byte-for-byte,
/// not merely parse to a similar object. No separate TOML parser exists here.
pub fn verify(a: std.mem.Allocator, input: Inputs) !Verified {
    var parsed = try parseManifest(a, input.envelope);
    defer parsed.deinit();
    const m = parsed.value;
    try payload(m.project, "project.toml", input.project, max_project_bytes);
    try payload(m.overlay, "overlay.json", input.overlay, overlay.max_document_bytes);
    try payload(m.audio, "overlay.wav", input.audio, max_audio_bytes);
    try payload(m.scene_manifest, "scene/manifest.json", input.scene_manifest, scene.max_manifest_bytes);
    var inner = try scene.parseManifestSupported(a, input.scene_manifest);
    defer inner.deinit();
    if (!std.mem.eql(u8, inner.value.profile, scene.constant_profile)) return error.UnsupportedOverlayCueTiming;
    if (inner.value.constant_tempo.?.bpm != m.bpm) return error.OverlayTempoMismatch;
    if (!inner.value.project_sha256.eql(scene.Hash.of(input.project))) return error.OverlayProjectBindingMismatch;
    var source = try project.parse(a, input.project);
    defer source.deinit();
    // This consumer cannot realize fixed-sidechain DSP. Optional author
    // metadata must not silently downgrade an explicitly composed project,
    // even when every payload and the inner project hash is self-consistent.
    for (source.metadata()) |entry| if (std.mem.eql(u8, entry.id, "bugu.fixed-sidechain.v1")) return error.SidechainRequiresExplicitBundle;
    var found = false;
    for (source.metadata()) |entry| if (std.mem.eql(u8, entry.id, metadata_id)) {
        if (found or !std.mem.eql(u8, entry.value, input.overlay)) return error.OverlayMetadataMismatch;
        found = true;
    };
    if (!found) return error.MissingOverlayMetadata;
    const definition = try overlay.parse(a, input.overlay);
    // Decode validates canonical WAV shape as well as the author-bound hash.
    // Callers decode again only when they actually construct the runtime.
    const pcm = try overlay.decode(a, &definition, input.audio);
    a.free(pcm);
    return .{ .definition = definition, .trigger_at_frame = m.trigger_at_frame, .bpm = m.bpm };
}

fn testManifest() Manifest {
    const digest = scene.Hash.of("x");
    return .{ .schema = schema, .profile = profile, .bpm = 128, .project = .{ .file = "project.toml", .bytes = 1, .sha256 = digest }, .overlay = .{ .file = "overlay.json", .bytes = 1, .sha256 = digest }, .audio = .{ .file = "overlay.wav", .bytes = 1, .sha256 = digest }, .scene_manifest = .{ .file = "scene/manifest.json", .bytes = 1, .sha256 = digest }, .trigger_at_frame = 8192, .max_real_voices = 9, .max_groups = 3, .max_stingers = 1 };
}
test "overlay envelope is a separate strict opt-in budget and clock contract" {
    const a = std.testing.allocator;
    var m = testManifest();
    const valid = try std.json.Stringify.valueAlloc(a, m, .{});
    defer a.free(valid);
    var parsed = try parseManifest(a, valid);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(u64, 8192), parsed.value.trigger_at_frame);
    m.max_real_voices = 8;
    const low = try std.json.Stringify.valueAlloc(a, m, .{});
    defer a.free(low);
    try std.testing.expectError(error.UnsupportedOverlayBudget, parseManifest(a, low));
    m = testManifest();
    m.trigger_at_frame = 8193;
    const unaligned = try std.json.Stringify.valueAlloc(a, m, .{});
    defer a.free(unaligned);
    try std.testing.expectError(error.InvalidOverlayTriggerFrame, parseManifest(a, unaligned));
    const floating = try std.mem.replaceOwned(u8, a, valid, "8192", "8192.0");
    defer a.free(floating);
    try std.testing.expectError(error.InvalidOverlayEnvelope, parseManifest(a, floating));
    const quoted = try std.mem.replaceOwned(u8, a, valid, "8192", "\"8192\"");
    defer a.free(quoted);
    try std.testing.expectError(error.InvalidOverlayEnvelope, parseManifest(a, quoted));
}
test "overlay envelope rejects unbound payload before project parse or audio decode" {
    const a = std.testing.allocator;
    const bytes = try std.json.Stringify.valueAlloc(a, testManifest(), .{});
    defer a.free(bytes);
    try std.testing.expectError(error.OverlayPayloadMismatch, verify(a, .{ .envelope = bytes, .project = "y", .overlay = "x", .audio = "x", .scene_manifest = "x" }));
    const m = testManifest();
    try std.testing.expectError(error.OverlayPayloadMismatch, payload(m.audio, "elsewhere.wav", "x", max_audio_bytes));
}

/// Small verify-layer fixture, not a compiled-bank qualification. All bytes
/// consumed by verify are real and hash-bound, including canonical PCM WAV.
/// The caller owns an arena so generated manifest paths have stable storage.
fn testVerifiedInputs(a: std.mem.Allocator, extra_metadata: []const u8) !Inputs {
    const wav = try a.alloc(u8, 46);
    @memset(wav, 0);
    @memcpy(wav[0..4], "RIFF");
    std.mem.writeInt(u32, wav[4..8], 38, .little);
    @memcpy(wav[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, wav[16..20], 16, .little);
    std.mem.writeInt(u16, wav[20..22], 1, .little);
    std.mem.writeInt(u16, wav[22..24], 1, .little);
    std.mem.writeInt(u32, wav[24..28], 48000, .little);
    std.mem.writeInt(u32, wav[28..32], 96000, .little);
    std.mem.writeInt(u16, wav[32..34], 2, .little);
    std.mem.writeInt(u16, wav[34..36], 16, .little);
    @memcpy(wav[36..40], "data");
    std.mem.writeInt(u32, wav[40..44], 2, .little);
    std.mem.writeInt(i16, wav[44..46], 8192, .little);
    const definition = try std.json.Stringify.valueAlloc(a, .{
        .schema = overlay.schema,
        .stinger_id = "0000000000000123",
        .source_path = "audio/overlay.wav",
        .audio_sha256 = scene.Hash.of(wav),
        .frames = @as(u32, 1),
        .sync = "next_beat",
    }, .{});
    var base = try project.new(a, .{});
    defer base.deinit();
    const source = try std.fmt.allocPrint(a, "{s}\n[[author_metadata]]\nid='bugu.stinger-overlay.v1'\noptional=true\nvalue='{s}'\n{s}", .{ base.canonicalSource(), definition, extra_metadata });
    const placeholder: scene.Payload = .{ .file = "unused", .bytes = 1, .sha256 = scene.Hash.of("x") };
    var inner: scene.Manifest = .{
        .schema = scene.schema,
        .profile = scene.constant_profile,
        .constant_tempo = try scene.wire.constant_tempo.facts(128),
        .quantum_frames = 256,
        .fade_frames = 6000,
        .bank = placeholder,
        .policy = placeholder,
        .script = placeholder,
        .preview_provenance = placeholder,
        .project_sha256 = scene.Hash.of(source),
        .content_sha256 = scene.Hash.of("x"),
        .platform_profile_sha256 = scene.Hash.of("x"),
        .initial_state_id = .{ .value = 1 },
        .states = &.{ .{ .id = .{ .value = 1 }, .segment_id = .{ .value = 11 }, .track_count = 4 }, .{ .id = .{ .value = 2 }, .segment_id = .{ .value = 12 }, .track_count = 4 } },
        .edges = &.{.{ .id = .{ .value = 3 }, .from = .{ .value = 1 }, .to = .{ .value = 2 } }},
        .sources = undefined,
    };
    for (&inner.sources, 0..) |*item, i| item.* = .{ .sound_id = .{ .value = i + 1 }, .path = try std.fmt.allocPrint(a, "audio/stem{d}.wav", .{i}), .bytes = 1, .sha256 = scene.Hash.of("x") };
    const inner_bytes = try std.json.Stringify.valueAlloc(a, inner, .{});
    var envelope = testManifest();
    envelope.project = .{ .file = "project.toml", .bytes = source.len, .sha256 = scene.Hash.of(source) };
    envelope.overlay = .{ .file = "overlay.json", .bytes = definition.len, .sha256 = scene.Hash.of(definition) };
    envelope.audio = .{ .file = "overlay.wav", .bytes = wav.len, .sha256 = scene.Hash.of(wav) };
    envelope.scene_manifest = .{ .file = "scene/manifest.json", .bytes = inner_bytes.len, .sha256 = scene.Hash.of(inner_bytes) };
    return .{ .envelope = try std.json.Stringify.valueAlloc(a, envelope, .{}), .project = source, .overlay = definition, .audio = wav, .scene_manifest = inner_bytes };
}

test "constant-tempo stinger verify accepts its profile but rejects hash-rebound sidechain metadata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ordinary = try testVerifiedInputs(a, "");
    const accepted = try verify(a, ordinary);
    try std.testing.expectEqual(@as(u64, 0x123), accepted.definition.stinger_id);
    try std.testing.expectEqual(@as(u32, 1), accepted.definition.frames);
    try std.testing.expectEqual(overlay.Sync.next_beat, accepted.definition.sync);
    // Both valid-looking and malformed definitions must fail by capability,
    // not because an attacker forgot to recompute any project/envelope hash.
    for ([_][]const u8{
        "[[author_metadata]]\nid='bugu.fixed-sidechain.v1'\noptional=true\nvalue='{\"schema\":\"bugu.sme.fixed-sidechain-author/v1\",\"profile\":\"v3_stinger_fixed_bus_sidechain_v1\",\"music_gain_db\":-6,\"sidechain_enabled\":true}'\n",
        "[[author_metadata]]\nid='bugu.fixed-sidechain.v1'\noptional=true\nvalue='{\"schema\":\"bugu.sme.fixed-sidechain-author/v1\",\"profile\":\"v3_stinger_fixed_bus_sidechain_v1\",\"music_gain_db\":0,\"sidechain_enabled\":false}'\n",
        "[[author_metadata]]\nid='bugu.fixed-sidechain.v1'\noptional=true\nvalue='not-json'\n",
    }) |metadata| {
        const composed = try testVerifiedInputs(a, metadata);
        try std.testing.expectError(error.SidechainRequiresExplicitBundle, verify(a, composed));
    }
}

test "constant-tempo envelope rejects legacy schema and unsupported BPM" {
    const a = std.testing.allocator;
    var m = testManifest();
    m.bpm = 121;
    const invalid = try std.json.Stringify.valueAlloc(a, m, .{});
    defer a.free(invalid);
    try std.testing.expectError(error.UnsupportedOverlayTempo, parseManifest(a, invalid));
    m = testManifest();
    m.schema = "bugu.sme.scene-stinger-bundle/v1";
    const old = try std.json.Stringify.valueAlloc(a, m, .{});
    defer a.free(old);
    try std.testing.expectError(error.UnsupportedOverlayEnvelope, parseManifest(a, old));
}
test "constant-tempo envelope rejects rebound inner BPM mismatch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var input = try testVerifiedInputs(a, "");
    var m = try parseManifest(a, input.envelope);
    defer m.deinit();
    m.value.bpm = 150;
    input.envelope = try std.json.Stringify.valueAlloc(a, m.value, .{});
    try std.testing.expectError(error.OverlayTempoMismatch, verify(a, input));
}

test "all five envelope BPMs require strict integer fields and reject unknown or duplicate keys" {
    const a = std.testing.allocator;
    for ([_]u32{ 120, 125, 128, 144, 150 }) |bpm| {
        var m = testManifest();
        m.bpm = bpm;
        const bytes = try std.json.Stringify.valueAlloc(a, m, .{});
        defer a.free(bytes);
        var accepted = try parseManifest(a, bytes);
        defer accepted.deinit();
        try std.testing.expectEqual(bpm, accepted.value.bpm);
    }
    const bytes = try std.json.Stringify.valueAlloc(a, testManifest(), .{});
    defer a.free(bytes);
    const floating = try std.mem.replaceOwned(u8, a, bytes, "\"bpm\":128", "\"bpm\":128.0");
    defer a.free(floating);
    try std.testing.expectError(error.InvalidOverlayEnvelope, parseManifest(a, floating));
    const quoted = try std.mem.replaceOwned(u8, a, bytes, "\"bpm\":128", "\"bpm\":\"128\"");
    defer a.free(quoted);
    try std.testing.expectError(error.InvalidOverlayEnvelope, parseManifest(a, quoted));
    for ([_][]const u8{ "\"bpm\":128,\"bpm\":128", "\"bpm\":128,\"unknown\":1" }) |replacement| {
        const malformed = try std.mem.replaceOwned(u8, a, bytes, "\"bpm\":128", replacement);
        defer a.free(malformed);
        if (parseManifest(a, malformed)) |value| {
            var unexpected = value;
            unexpected.deinit();
            return error.NonStrictEnvelopeAccepted;
        } else |_| {}
    }
}

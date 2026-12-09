//! Explicit fixed sidechain composition; no legacy consumer fallback.
//! The inner V3 manifest and its exact five-file inventory remain unchanged.
const std = @import("std");
pub const scene = @import("sme-scene-graph-bundle-v3");
pub const overlay = @import("sme-stinger-overlay-source-v1");
const project = @import("sme-author-project");
pub const sidechain = @import("sme-fixed-sidechain-source-v1");
const composition = @import("sme-author-constant-tempo-stinger-sidechain-validation-v1");
const graph_source = @import("sme-author-graph-source-v3");
pub const schema = "bugu.sme.scene-constant-tempo-stinger-sidechain-bundle/v1";
pub const profile = "offline_constant_tempo_v3_resident_stinger_sidechain_v1";
pub const metadata_id = "bugu.stinger-overlay.v1";
pub const filenames = [_][]const u8{ "envelope.json", "project.toml", "sidechain.json", "overlay.json", "overlay.wav" };
pub const scene_directory = "scene";
pub const max_manifest_bytes: usize = 16 * 1024;
pub const max_project_bytes = project.source_byte_limit;
pub const max_audio_bytes: usize = 44 + overlay.max_frames * 2;
pub const max_sidechain_bytes = sidechain.max_document_bytes;
pub const max_frames: u64 = 1_048_576;
pub const Manifest = struct {
    schema: []const u8,
    profile: []const u8,
    bpm: u32,
    dsp_contract_version: u32,
    dsp_contract_sha256: scene.Hash,
    project: scene.Payload,
    sidechain: scene.Payload,
    overlay: scene.Payload,
    audio: scene.Payload,
    scene_manifest: scene.Payload,
    trigger_at_frame: u64,
    max_real_voices: u16,
    max_groups: u16,
    max_stingers: u16,
};
pub const Inputs = struct {
    envelope: []const u8,
    project: []const u8,
    sidechain: []const u8,
    overlay: []const u8,
    audio: []const u8,
    scene_manifest: []const u8,
    scene_bank: []const u8,
    scene_policy: []const u8,
    scene_script: []const u8,
    scene_provenance: []const u8,
};
pub const Verified = struct { definition: overlay.Definition, sidechain: sidechain.Definition, trigger_at_frame: u64, bpm: u32 };
pub const dsp_contract_version: u32 = 1;
// Stable UTF-8 canonical descriptor. Numeric values come from the frozen shared
// author contract, never from envelope claims or arbitrary caller JSON.
const f = sidechain.Fixed;
pub const canonical_dsp_descriptor = std.fmt.comptimePrint(
    "bugu.fixed-sidechain-dsp/v1;rate={d};buses=Music,Stinger,Master;channels={d};edges=Music>Master:1,Stinger>Master:1;detector=Stinger.post_bus.peak;peak={d};rms={d};threshold={d};ratio={d};knee={d};attack={d};hold={d};release={d};lookahead={d};makeup={d};signal_cap={d};automation_cap={d};combined_cap={d};meter={d};peak_weights=L1_R1_max_not_sum;mono_to_stereo=L0.70710678_R0.70710678;music_gain=authored_integer_db;sidechain_enabled=authored_bool;final_mixer_clip=minus1_plus1",
    .{ f.sample_rate_hz, f.channels, f.detector_peak_window_frames, f.detector_rms_window_frames, f.threshold_db, f.ratio, f.knee_db, f.attack_frames, f.hold_frames, f.release_frames, f.lookahead_frames, f.makeup_db, f.signal_cap_db, f.automation_cap_db, f.combined_cap_db, f.meter_window_frames },
);
pub fn dspContractHash() scene.Hash {
    return scene.Hash.of(canonical_dsp_descriptor);
}
pub const inventory = [_][]const u8{ "envelope.json", "project.toml", "sidechain.json", "overlay.json", "overlay.wav", "scene/bank.smebank", "scene/scene-policy.json", "scene/scene-script.json", "scene/preview-provenance.json", "scene/manifest.json" };
/// Supply actual enumerated regular-file paths, never an expected inventory.
pub fn verifyInventory(actual: []const []const u8) !void {
    if (actual.len != inventory.len) return error.InvalidSidechainInventory;
    var seen: u16 = 0;
    for (actual) |path| {
        const index = for (inventory, 0..) |expected, i| {
            if (std.mem.eql(u8, path, expected)) break i;
        } else return error.InvalidSidechainInventory;
        const bit = @as(u16, 1) << @as(u4, @intCast(index));
        if (seen & bit != 0) return error.InvalidSidechainInventory;
        seen |= bit;
    }
}
pub fn parseManifest(a: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(Manifest) {
    if (bytes.len == 0 or bytes.len > max_manifest_bytes) return error.InvalidSidechainEnvelope;
    var tree = try std.json.parseFromSlice(std.json.Value, a, bytes, .{ .duplicate_field_behavior = .@"error" });
    defer tree.deinit();
    if (tree.value != .object) return error.InvalidSidechainEnvelope;
    for ([_][]const u8{ "bpm", "dsp_contract_version", "trigger_at_frame", "max_real_voices", "max_groups", "max_stingers" }) |key| {
        const value = tree.value.object.get(key) orelse return error.InvalidSidechainEnvelope;
        if (value != .integer or value.integer < 0) return error.InvalidSidechainEnvelope;
    }
    for ([_][]const u8{ "project", "sidechain", "overlay", "audio", "scene_manifest" }) |key| {
        const value = tree.value.object.get(key) orelse return error.InvalidSidechainEnvelope;
        if (value != .object) return error.InvalidSidechainEnvelope;
        const count = value.object.get("bytes") orelse return error.InvalidSidechainEnvelope;
        if (count != .integer or count.integer <= 0) return error.InvalidSidechainEnvelope;
    }
    var parsed = try std.json.parseFromSlice(Manifest, a, bytes, .{ .allocate = .alloc_always, .ignore_unknown_fields = false, .duplicate_field_behavior = .@"error" });
    errdefer parsed.deinit();
    const m = parsed.value;
    if (!std.mem.eql(u8, m.schema, schema) or !std.mem.eql(u8, m.profile, profile)) return error.UnsupportedSidechainEnvelope;
    _ = try scene.wire.constant_tempo.facts(m.bpm);
    if (m.dsp_contract_version != dsp_contract_version or !m.dsp_contract_sha256.eql(dspContractHash())) return error.UnsupportedSidechainDspContract;
    if (m.max_real_voices != 9 or m.max_groups != 3 or m.max_stingers != 1) return error.UnsupportedSidechainBudget;
    if (m.trigger_at_frame == 0 or m.trigger_at_frame % 256 != 0 or m.trigger_at_frame >= max_frames) return error.InvalidSidechainTriggerFrame;
    return parsed;
}
fn payload(value: scene.Payload, name: []const u8, bytes: []const u8, limit: usize) !void {
    if (!std.mem.eql(u8, value.file, name) or bytes.len == 0 or bytes.len > limit or value.bytes != bytes.len or !value.sha256.eql(scene.Hash.of(bytes))) return error.SidechainPayloadMismatch;
}
/// Verifies retained bytes only. IO must use held no-follow regular-file handles.
/// The metadata's decoded string bytes must match overlay.json byte-for-byte,
/// not merely parse to a similar object. No separate TOML parser exists here.
pub fn verify(a: std.mem.Allocator, input: Inputs) !Verified {
    var parsed = try parseManifest(a, input.envelope);
    defer parsed.deinit();
    const m = parsed.value;
    try payload(m.project, "project.toml", input.project, max_project_bytes);
    try payload(m.sidechain, "sidechain.json", input.sidechain, max_sidechain_bytes);
    try payload(m.overlay, "overlay.json", input.overlay, overlay.max_document_bytes);
    try payload(m.audio, "overlay.wav", input.audio, max_audio_bytes);
    try payload(m.scene_manifest, "scene/manifest.json", input.scene_manifest, scene.max_manifest_bytes);
    const resident = try overlay.parse(a, input.overlay);
    const pcm = try overlay.decode(a, &resident, input.audio);
    a.free(pcm);
    var inner = try scene.parseManifestSupported(a, input.scene_manifest);
    defer inner.deinit();
    if (!std.mem.eql(u8, inner.value.profile, scene.constant_profile)) return error.UnsupportedSidechainCueTiming;
    if (inner.value.constant_tempo == null or inner.value.constant_tempo.?.bpm != m.bpm) return error.OverlayTempoMismatch;
    if (!inner.value.project_sha256.eql(scene.Hash.of(input.project))) return error.SidechainProjectBindingMismatch;
    var source = try composition.validate(a, .{ .project_source = input.project, .policy = input.scene_policy, .sidechain_definition = input.sidechain, .overlay_definition = input.overlay, .overlay_wav = input.audio });
    defer source.deinit();
    const actual = try scene.inspectVerified(a, .{ .manifest = input.scene_manifest, .bank = input.scene_bank, .policy = input.scene_policy, .script = input.scene_script, .provenance = input.scene_provenance }, null);
    if (actual.constant_tempo == null or actual.constant_tempo.?.bpm != m.bpm) return error.OverlayTempoMismatch;
    if (actual.cue_exit_timing) return error.UnsupportedSidechainCueTiming;
    const authored = try graph_source.profileSupported(source.sourceAST(), try scene.wire.Policy.parseSupported(a, input.scene_policy), null);
    if (!authored.graph.semanticSnapshot().eql(&actual.graph.semanticSnapshot())) return error.SidechainCompiledGraphMismatch;
    return .{ .definition = resident, .sidechain = try sidechain.parse(a, input.sidechain), .trigger_at_frame = m.trigger_at_frame, .bpm = m.bpm };
}

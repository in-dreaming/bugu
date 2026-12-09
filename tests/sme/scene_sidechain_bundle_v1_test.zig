//! Public verifier rejection tests. These do not qualify a compiled package
//! or execute DSP. Payload mutations below rebind all relevant outer hashes.
const std = @import("std");
const wire = @import("sme-scene-sidechain-bundle-v1");
const scene = wire.scene;
const overlay = wire.overlay;
const sidechain_definition = "{\"schema\":\"bugu.sme.fixed-sidechain-author/v1\",\"profile\":\"v3_stinger_fixed_bus_sidechain_v1\",\"music_gain_db\":0,\"sidechain_enabled\":true}";
fn testBoundInputs(a: std.mem.Allocator, extra_metadata: []const u8) !wire.Inputs {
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
    const base = "schema = \"bugu.music.source/v1\"\ngeneration = 1\ninitial_state = \"initial\"\nprofile = \"base\"\n[[states]]\nid = \"initial\"\n[[platforms]]\nid = \"base\"\n";
    const source = try std.fmt.allocPrint(a, "{s}\n[[author_metadata]]\nid='bugu.stinger-overlay.v1'\noptional=true\nvalue='{s}'\n{s}", .{ base, definition, try std.fmt.allocPrint(a, "[[author_metadata]]\nid='bugu.fixed-sidechain.v1'\noptional=true\nvalue='{s}'\n{s}", .{ sidechain_definition, extra_metadata }) });
    const placeholder: scene.Payload = .{ .file = "unused", .bytes = 1, .sha256 = scene.Hash.of("x") };
    var inner: scene.Manifest = .{
        .schema = scene.schema,
        .profile = scene.profile,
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
    var envelope: wire.Manifest = .{ .schema = wire.schema, .profile = wire.profile, .dsp_contract_version = wire.dsp_contract_version, .dsp_contract_sha256 = wire.dspContractHash(), .project = undefined, .sidechain = .{ .file = "sidechain.json", .bytes = sidechain_definition.len, .sha256 = scene.Hash.of(sidechain_definition) }, .overlay = undefined, .audio = undefined, .scene_manifest = undefined, .trigger_at_frame = 8192, .max_real_voices = 9, .max_groups = 3, .max_stingers = 1 };
    envelope.project = .{ .file = "project.toml", .bytes = source.len, .sha256 = scene.Hash.of(source) };
    envelope.overlay = .{ .file = "overlay.json", .bytes = definition.len, .sha256 = scene.Hash.of(definition) };
    envelope.audio = .{ .file = "overlay.wav", .bytes = wav.len, .sha256 = scene.Hash.of(wav) };
    envelope.scene_manifest = .{ .file = "scene/manifest.json", .bytes = inner_bytes.len, .sha256 = scene.Hash.of(inner_bytes) };
    return .{ .envelope = try std.json.Stringify.valueAlloc(a, envelope, .{}), .project = source, .overlay = definition, .audio = wav, .scene_manifest = inner_bytes, .sidechain = sidechain_definition, .scene_bank = "x", .scene_policy = scene.wire.canonical_policy, .scene_script = "x", .scene_provenance = "x" };
}

fn rebound(a: std.mem.Allocator, input: wire.Inputs) !wire.Inputs {
    var parsed = try wire.parseManifest(a, input.envelope);
    defer parsed.deinit();
    var m = parsed.value;
    m.project = .{ .file = "project.toml", .bytes = input.project.len, .sha256 = scene.Hash.of(input.project) };
    m.sidechain = .{ .file = "sidechain.json", .bytes = input.sidechain.len, .sha256 = scene.Hash.of(input.sidechain) };
    m.overlay = .{ .file = "overlay.json", .bytes = input.overlay.len, .sha256 = scene.Hash.of(input.overlay) };
    m.audio = .{ .file = "overlay.wav", .bytes = input.audio.len, .sha256 = scene.Hash.of(input.audio) };
    m.scene_manifest = .{ .file = "scene/manifest.json", .bytes = input.scene_manifest.len, .sha256 = scene.Hash.of(input.scene_manifest) };
    var result = input;
    result.envelope = try std.json.Stringify.valueAlloc(a, m, .{});
    return result;
}

test "sidechain strict envelope validates frozen contract not caller digest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const input = try testBoundInputs(a, "");
    var parsed = try wire.parseManifest(a, input.envelope);
    defer parsed.deinit();
    try std.testing.expect(parsed.value.dsp_contract_sha256.eql(scene.Hash.of(wire.canonical_dsp_descriptor)));
    var changed = input;
    var m = parsed.value;
    m.dsp_contract_sha256 = scene.Hash.of("attacker-selected-equivalent-contract");
    changed.envelope = try std.json.Stringify.valueAlloc(a, m, .{});
    try std.testing.expectError(error.UnsupportedSidechainDspContract, wire.verify(a, changed));
    m = parsed.value;
    m.dsp_contract_version += 1;
    changed.envelope = try std.json.Stringify.valueAlloc(a, m, .{});
    try std.testing.expectError(error.UnsupportedSidechainDspContract, wire.verify(a, changed));
    m = parsed.value;
    m.sidechain.file = "overlay.json";
    changed.envelope = try std.json.Stringify.valueAlloc(a, m, .{});
    try std.testing.expectError(error.SidechainPayloadMismatch, wire.verify(a, changed));
    m = parsed.value;
    m.max_real_voices = 8;
    changed.envelope = try std.json.Stringify.valueAlloc(a, m, .{});
    try std.testing.expectError(error.UnsupportedSidechainBudget, wire.verify(a, changed));
    for ([_][]const u8{ "1.0", "1e0", "\"1\"" }) |number| {
        changed.envelope = try std.mem.replaceOwned(u8, a, input.envelope, "\"dsp_contract_version\":1", try std.fmt.allocPrint(a, "\"dsp_contract_version\":{s}", .{number}));
        try std.testing.expectError(error.InvalidSidechainEnvelope, wire.verify(a, changed));
    }
}

test "sidechain verify rejects cross-binding mutations after outer hashes are recomputed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const input = try testBoundInputs(a, "");
    var changed = input;
    changed.sidechain = try std.mem.replaceOwned(u8, a, input.sidechain, "\"music_gain_db\":0", "\"music_gain_db\":-6");
    try std.testing.expectError(error.CompositionDefinitionMismatch, wire.verify(a, try rebound(a, changed)));
    changed = input;
    const audio = try a.dupe(u8, input.audio);
    audio[audio.len - 1] ^= 1;
    changed.audio = audio;
    try std.testing.expectError(error.OverlayAudioHashMismatch, wire.verify(a, try rebound(a, changed)));
    changed = input;
    changed.project = try std.mem.concat(a, u8, &.{ input.project, "\n# changed original source\n" });
    try std.testing.expectError(error.SidechainProjectBindingMismatch, wire.verify(a, try rebound(a, changed)));
    changed = input;
    changed.scene_manifest = try std.mem.replaceOwned(u8, a, input.scene_manifest, scene.profile, scene.cue_profile);
    try std.testing.expectError(error.UnsupportedSidechainCueTiming, wire.verify(a, try rebound(a, changed)));
    // Even an internally hash-consistent envelope is not enough: this source
    // skeleton is not a real fixed V3 scene, so public verify must reject it.
    try std.testing.expectError(error.InvalidGraphSourceV3, wire.verify(a, input));
}

test "sidechain inventory is exactly five outer and five inner regular-file names" {
    try wire.verifyInventory(&wire.inventory);
    var names = wire.inventory;
    names[0] = "extra.json";
    try std.testing.expectError(error.InvalidSidechainInventory, wire.verifyInventory(&names));
    names = wire.inventory;
    names[0] = names[1];
    try std.testing.expectError(error.InvalidSidechainInventory, wire.verifyInventory(&names));
    try std.testing.expectError(error.InvalidSidechainInventory, wire.verifyInventory(wire.inventory[0..9]));
}

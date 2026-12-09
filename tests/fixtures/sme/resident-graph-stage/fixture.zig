//! Real five-WAV authored common-Platform plain/graph stage fixture.
//! Source-level variants only. No decoded string-index transplantation or runtime metadata.
const std = @import("std");
const audio = @import("bugu_audio");
const rt = audio.runtime;
const bank = @import("sme-bank");
const compiler = @import("sme-compiler");
const producer = @import("sme-music-policy-compiler");
const pf = @import("sme-music-policy-fixture");
const base = @import("sme-bus-bank-fixture");
pub const source_base = base;
pub const Built = struct {
    result: compiler.BuildResult,
    bytes: []const u8,
    platform: bank.schema.Platform,
    profile: rt.virtual_voice.VoiceCapacityProfile,
    graph_profile: ?rt.bus_runtime.bg.Profile,
    content_hash: [32]u8,
    source_reads: usize,
    pub fn deinit(self: *Built) void {
        self.result.deinit();
        self.* = undefined;
    }
};
pub fn buildPlain(a: std.mem.Allocator) !Built {
    return buildVariant(a, true, false);
}
pub fn buildGraph(a: std.mem.Allocator, dynamic: bool) !Built {
    return buildVariant(a, false, dynamic);
}
fn replaceOne(a: std.mem.Allocator, text: []const u8, from: []const u8, to: []const u8) ![]u8 {
    if (std.mem.count(u8, text, from) != 1) return error.FixtureSourceChanged;
    return std.mem.replaceOwned(u8, a, text, from, to);
}
fn buildVariant(a: std.mem.Allocator, plain: bool, dynamic: bool) !Built {
    const session = try pf.Session.create(a, false);
    defer session.deinit();
    const original = try base.stereoSource(a, rt.channel_layout.mono);
    defer a.free(original);
    const enabled = try replaceOne(a, original, "id=\"compressor\"\nkind=\"compressor\"\ndetector_bus=\"dialogue\"\npreset=\"dialogue-preset\"\nbypass=true\n", "id=\"compressor\"\nkind=\"compressor\"\ndetector_bus=\"dialogue\"\npreset=\"dialogue-preset\"\nbypass=false\n");
    defer a.free(enabled);
    // Zero authored send gain simplifies the independent scalar oracle. The
    // complete graph still has its declared longest 7-frame alignment path.
    const dry = try replaceOne(a, enabled, "id=\"send\"\nsource=\"early-mono\"\ndestination=\"wet\"\ngain=0.5\n", "id=\"send\"\nsource=\"early-mono\"\ndestination=\"wet\"\ngain=0\n");
    defer a.free(dry);
    const authored = if (dynamic) try replaceOne(a, dry, "attack_frames=0\nhold_frames=0\nrelease_frames=0\n", "attack_frames=4\nhold_frames=0\nrelease_frames=64\n") else try a.dupe(u8, dry);
    defer a.free(authored);
    const ast = try compiler.parse(a, authored);
    session.ast.deinit();
    session.ast = ast;
    if (session.ast.tables.platforms.len != 1 or session.ast.tables.buses.len != 6) return error.FixtureSourceChanged;
    const platform = &@constCast(session.ast.tables.platforms)[session.ast.metadata.profile];
    platform.profile_hash = rt.virtual_voice.platformHash(platform.*);
    const actual_platform = platform.*;
    const profile: rt.virtual_voice.VoiceCapacityProfile = .{
        .platform_id = actual_platform.key.id,
        .platform_hash = actual_platform.profile_hash,
        .segment_resident_limit_bytes = actual_platform.resident_limit_bytes,
        .max_real_voices = 8,
        .max_virtual_voices = 1,
        .max_groups = 8,
        .max_stingers = 2,
    };
    _ = try rt.virtual_voice.admitWithPlatform(actual_platform, profile);
    if (plain) {
        // Strip declarations BEFORE genuine compiler passes, keeping this AST's
        // original complete string table and all five media inputs intact.
        inline for (.{ "graph_configs", "graph_nodes", "graph_edges", "graph_matrices", "graph_effects", "graph_presets", "graph_targets" }) |field|
            @field(session.ast.tables, field) = &.{};
        session.ast.metadata.required_capabilities &= ~bank.schema.bit(.bus_graph);
        session.ast.tables.buses = session.ast.tables.buses[0..1];
    } else {
        session.ast.metadata.required_capabilities |= bank.schema.bit(.music_policy_v1);
        const cues = try session.ast.arena.allocator().dupe(bank.schema.Cue, session.ast.tables.cues);
        if (cues.len != 5 or cues[4].segment != 2) return error.FixtureSourceChanged;
        cues[4].kind = .stinger;
        session.ast.tables.cues = cues;
        const rows = [_]producer.source.Stinger{.{ .key = cues[4].key, .segment = 2, .cue = 4, .overrides = .{} }};
        try producer.attach(&session.ast, .{ .sample_rate = 48000, .max_stingers = 4, .platform = .{ .stinger = .{ .sync = .immediate, .conflict = .@"defer", .max_polyphony = 1, .repeat_frames = 0, .deadline_frames = 20000, .duck_preset = @as(?u64, null) } }, .stingers = &rows });
    }
    var result = try session.build();
    errdefer result.deinit();
    var decoded = try bank.MusicBank.load(a, result.bytes);
    defer decoded.deinit();
    const roundtrip = decoded.tables.platforms[decoded.metadata.profile];
    if (!std.meta.eql(roundtrip, actual_platform)) return error.FixturePlatformChanged;
    _ = try rt.virtual_voice.admitWithPlatform(roundtrip, profile);
    if (session.reads < 5 or decoded.tables.sounds.len != 5 or decoded.tables.layers.len != 5) return error.FixtureSourceChanged;
    for (decoded.tables.sounds) |sound| if (sound.storage != .resident or sound.frames != base.segment_frames) return error.FixtureSourceChanged;
    for (decoded.tables.layers) |layer| if (layer.required != 1 or layer.bus != 0) return error.FixtureSourceChanged;
    var graph_profile: ?rt.bus_runtime.bg.Profile = null;
    if (plain) {
        if (decoded.bus_graph != null or decoded.tables.buses.len != 1 or bank.schema.policyEnabled(decoded.metadata) or decoded.tables.stinger_policies.len != 0) return error.FixtureSourceChanged;
    } else {
        const graph = decoded.bus_graph orelse return error.MissingGraph;
        graph_profile = graph.profile;
        if (!bank.schema.policyEnabled(decoded.metadata) or decoded.tables.stinger_policies.len != 1 or decoded.tables.graph_presets.len != 1) return error.FixtureSourceChanged;
        const preset = decoded.tables.graph_presets[0];
        if (preset.attack_frames != @as(u32, if (dynamic) 4 else 0) or preset.hold_frames != 0 or preset.release_frames != @as(u32, if (dynamic) 64 else 0) or preset.lookahead_frames != 3) return error.FixtureSourceChanged;
        var compressors: usize = 0;
        for (decoded.tables.graph_effects) |effect| if (effect.kind == .compressor) {
            if (effect.bypass != 0) return error.FixtureSourceChanged;
            compressors += 1;
        };
        if (compressors != 1) return error.FixtureSourceChanged;
    }
    return .{ .result = result, .bytes = result.bytes, .platform = roundtrip, .profile = profile, .graph_profile = graph_profile, .content_hash = decoded.content_hash, .source_reads = session.reads };
}

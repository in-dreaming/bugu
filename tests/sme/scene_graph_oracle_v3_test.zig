//! Independent oracle expectations, not self-generated PCM execution evidence.
const std = @import("std");
const oracle = @import("sme-scene-graph-oracle-v3");
const t = std.testing;

fn fixture() oracle.Graph {
    // Deliberately nonzero initial index. Both routes reach a common sink, and
    // nothing invents an edge returning the sink to an old four-state cycle.
    var graph: oracle.Graph = .{ .count = 5, .edge_count = 5, .initial = 1 };
    graph.names[0..5].* = .{ "left", "initial", "right", "join", "sink" };
    graph.state_ids[0..5].* = .{ 10, 20, 30, 40, 50 };
    graph.edges[0] = .{ .id = 101, .from = 1, .to = 0 };
    graph.edges[1] = .{ .id = 102, .from = 1, .to = 2 };
    graph.edges[2] = .{ .id = 103, .from = 0, .to = 3 };
    graph.edges[3] = .{ .id = 104, .from = 2, .to = 3 };
    graph.edges[4] = .{ .id = 105, .from = 3, .to = 4 };
    return graph;
}

test "V3 oracle identities are nonzero exact lowercase sixteen hex" {
    try t.expectEqual(@as(u64, 1), try oracle.parseIdentity("0000000000000001"));
    try t.expectEqual(std.math.maxInt(u64), try oracle.parseIdentity("ffffffffffffffff"));
    for ([_][]const u8{ "0", "1", "0000000000000000", "000000000000000A", "00000000000000ag", " 000000000000001", "0x00000000000001", "00000000000000001", "-000000000000001" }) |invalid| {
        try t.expectError(error.InvalidIdentity, oracle.parseIdentity(invalid));
    }
}

test "V3 oracle follows caller-selected branch join sink and nonzero initial" {
    const graph = fixture();
    const left = try oracle.resolveExpectedRoute(&graph, &.{ "initial", "left", "join", "sink" });
    try t.expectEqual(@as(usize, 4), left.count);
    try t.expectEqualSlices(usize, &.{ 1, 0, 3, 4 }, left.states[0..left.count]);
    try t.expectEqualSlices(u64, &.{ 101, 103, 105 }, left.edge_ids[0 .. left.count - 1]);
    const right = try oracle.resolveExpectedRoute(&graph, &.{ "initial", "right", "join", "sink" });
    try t.expectEqualSlices(u64, &.{ 102, 104, 105 }, right.edge_ids[0 .. right.count - 1]);
}

test "V3 oracle stop is legal at initial branch join or sink" {
    const graph = fixture();
    for ([_][]const []const u8{ &.{"initial"}, &.{ "initial", "right" }, &.{ "initial", "right", "join" }, &.{ "initial", "right", "join", "sink" } }, 1..) |names, count| {
        const route = try oracle.resolveExpectedRoute(&graph, names);
        try t.expectEqual(count, route.count);
    }
}

test "V3 oracle rejects old cycle edge incorrect initial or unknown author state" {
    const graph = fixture();
    try t.expectError(error.MissingExpectedRouteEdge, oracle.resolveExpectedRoute(&graph, &.{ "initial", "right", "left" }));
    try t.expectError(error.MissingExpectedRouteEdge, oracle.resolveExpectedRoute(&graph, &.{ "initial", "right", "join", "sink", "initial" }));
    try t.expectError(error.ExpectedRouteMustStartAtInitial, oracle.resolveExpectedRoute(&graph, &.{ "left", "join" }));
    try t.expectError(error.UnknownExpectedRouteState, oracle.resolveExpectedRoute(&graph, &.{ "initial", "0000000000000030" }));
    try t.expectError(error.UnknownExpectedRouteState, oracle.resolveExpectedRoute(&graph, &.{ "initial", "unknown" }));
}

test "V3 oracle rejects ambiguous edges and route budget overflow" {
    var graph = fixture();
    graph.edges[5] = .{ .id = 106, .from = 1, .to = 2 };
    graph.edge_count = 6;
    try t.expectError(error.AmbiguousExpectedRouteEdge, oracle.resolveExpectedRoute(&graph, &.{ "initial", "right" }));
    try t.expectError(error.InvalidExpectedRouteLength, oracle.resolveExpectedRoute(&graph, &.{}));
    try t.expectError(error.InvalidExpectedRouteLength, oracle.resolveExpectedRoute(&graph, &.{ "initial", "right", "join", "sink", "initial", "right", "join", "sink", "initial", "right" }));
}

test "V3 oracle binds every source path to real authored sound IDs" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, "schema=\"bugu.music.source/v1\"\ninitial_state = 'initial' # explicit author ID\n");
    for (0..16) |i| {
        const record = try std.fmt.allocPrint(a, "[[sounds]]\nid=\"sound-{d}\"\nsource=\"audio/source-{d}.wav\"\n", .{ i, i });
        try text.appendSlice(a, record);
    }
    const catalog = try oracle.sourceCatalog(a, text.items);
    try t.expectEqualStrings("initial", catalog.initial_state);
    try oracle.verifySourceMapping(&catalog, "sound-15", "audio/source-15.wav");
    try t.expectError(error.SourcePathMismatch, oracle.verifySourceMapping(&catalog, "sound-15", "audio/source-0.wav"));
    try t.expectError(error.SourceIdentityMismatch, oracle.verifySourceMapping(&catalog, "missing-sound", "audio/source-0.wav"));
    // A changed real TOML mapping must invalidate the retained manifest mapping.
    const changed = try std.mem.replaceOwned(u8, a, text.items, "source-15.wav", "elsewhere.wav");
    const changed_catalog = try oracle.sourceCatalog(a, changed);
    try t.expectError(error.SourcePathMismatch, oracle.verifySourceMapping(&changed_catalog, "sound-15", "audio/source-15.wav"));
}

test "V3 oracle source content rejects size or hash tampering" {
    const bytes = "original media bytes";
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    const hex = std.fmt.bytesToHex(hash, .lower);
    try oracle.verifyContentHash(bytes, bytes.len, &hex);
    try t.expectError(error.SourceContentMismatch, oracle.verifyContentHash("tampered media byte", bytes.len, &hex));
    try t.expectError(error.SourceContentMismatch, oracle.verifyContentHash(bytes, bytes.len + 1, &hex));
    try t.expectError(error.SourceContentMismatch, oracle.verifyContentHash(bytes, bytes.len, "0000000000000000000000000000000000000000000000000000000000000000"));
}

test "V3 oracle import metadata binds source bytes and independently normalized PCM" {
    const frames = 384000;
    const wav = try t.allocator.alloc(u8, 44 + frames * 2);
    defer t.allocator.free(wav);
    @memset(wav, 0);
    @memcpy(wav[0..4], "RIFF");
    std.mem.writeInt(u32, wav[4..8], @intCast(wav.len - 8), .little);
    @memcpy(wav[8..12], "WAVE");
    @memcpy(wav[12..16], "fmt ");
    std.mem.writeInt(u32, wav[16..20], 16, .little);
    std.mem.writeInt(u16, wav[20..22], 1, .little);
    std.mem.writeInt(u16, wav[22..24], 1, .little);
    std.mem.writeInt(u32, wav[24..28], 48000, .little);
    std.mem.writeInt(u32, wav[28..32], 96000, .little);
    std.mem.writeInt(u16, wav[32..34], 2, .little);
    std.mem.writeInt(u16, wav[34..36], 16, .little);
    @memcpy(wav[36..40], "data");
    std.mem.writeInt(u32, wav[40..44], frames * 2, .little);
    var source_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(wav, &source_hash, .{});
    var normalized = std.crypto.hash.sha2.Sha256.init(.{});
    for (0..frames) |_| normalized.update(&.{ 0, 0, 0, 0 });
    const normalized_hash = normalized.finalResult();
    const Sound = @typeInfo(@TypeOf(oracle.verifySourceImport)).@"fn".params[1].type.?;
    const sound: Sound = .{ .frames = frames, .normalized_hash = normalized_hash };
    const Import = @typeInfo(@TypeOf(oracle.verifySourceImport)).@"fn".params[2].type.?;
    var imported: Import = .{ .source_hash = source_hash, .normalized_hash = normalized_hash, .source_format = .wav_integer, .source_frames = frames, .target_frames = frames, .loop_present = 1, .source_loop_end = frames, .target_loop_end = frames };
    _ = try oracle.verifySourceImport(wav, sound, imported);
    imported.source_hash[0] ^= 1;
    try t.expectError(error.ImportSourceHashMismatch, oracle.verifySourceImport(wav, sound, imported));
    imported.source_hash = source_hash;
    imported.source_frames -= 1;
    try t.expectError(error.ImportFormatMismatch, oracle.verifySourceImport(wav, sound, imported));
    imported.source_frames = frames;
    imported.target_loop_end -= 1;
    try t.expectError(error.ImportLoopMismatch, oracle.verifySourceImport(wav, sound, imported));
    imported.target_loop_end = frames;
    imported.normalized_hash[0] ^= 1;
    try t.expectError(error.ImportNormalizedPcmMismatch, oracle.verifySourceImport(wav, sound, imported));
}

test "V3 oracle never treats report route as caller expectation" {
    const graph = fixture();
    const expected = try oracle.resolveExpectedRoute(&graph, &.{ "initial", "left", "join", "sink" });
    try oracle.verifyRouteClaimIds(&graph, &expected, &.{ "0000000000000014", "000000000000000a", "0000000000000028", "0000000000000032" }, &.{ "0000000000000065", "0000000000000067", "0000000000000069" });
    // Right branch is legal in this same bank, but it was not requested.
    try t.expectError(error.ExpectedRouteClaimMismatch, oracle.verifyRouteClaimIds(&graph, &expected, &.{ "0000000000000014", "000000000000001e", "0000000000000028", "0000000000000032" }, &.{ "0000000000000066", "0000000000000068", "0000000000000069" }));
    // Correct states cannot conceal a substituted edge identity.
    try t.expectError(error.ExpectedRouteClaimMismatch, oracle.verifyRouteClaimIds(&graph, &expected, &.{ "0000000000000014", "000000000000000a", "0000000000000028", "0000000000000032" }, &.{ "0000000000000066", "0000000000000067", "0000000000000069" }));
}

test "V3 oracle output inventory rejects missing extra duplicate and substituted files" {
    try oracle.verifyOutputInventoryNames(&oracle.output_files);
    try t.expectError(error.InvalidOutputInventory, oracle.verifyOutputInventoryNames(oracle.output_files[0..6]));
    try t.expectError(error.InvalidOutputInventory, oracle.verifyOutputInventoryNames(&(oracle.output_files ++ [_][]const u8{"extra.json"})));
    var duplicate = oracle.output_files;
    duplicate[6] = duplicate[0];
    try t.expectError(error.InvalidOutputInventory, oracle.verifyOutputInventoryNames(&duplicate));
    duplicate[6] = "extra.json";
    try t.expectError(error.InvalidOutputInventory, oracle.verifyOutputInventoryNames(&duplicate));
}

test "V3 oracle output artifact manifest binds six real payload hashes and total budget" {
    const hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    var actual: [6]oracle.OutputFile = undefined;
    for (&actual, 0..) |*file, i| file.* = .{ .name = oracle.output_files[i], .bytes = 100 + i, .sha256 = hash };
    var claims = actual;
    var manifest: oracle.OutputManifest = .{ .schema = "bugu.sme.scene-project-artifacts/v3", .result = "passed", .files = &claims, .listed_bytes = 615, .output_budget_bytes = 8 * 1024 * 1024, .self_hash_excluded = true };
    try oracle.verifyOutputArtifacts(manifest, &actual, 900);
    claims[3].sha256 = "1123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    try t.expectError(error.OutputArtifactMismatch, oracle.verifyOutputArtifacts(manifest, &actual, 900));
    claims = actual;
    claims[4].bytes += 1;
    try t.expectError(error.OutputArtifactMismatch, oracle.verifyOutputArtifacts(manifest, &actual, 900));
    claims = actual;
    claims[5] = claims[0];
    try t.expectError(error.OutputArtifactMismatch, oracle.verifyOutputArtifacts(manifest, &actual, 900));
    claims = actual;
    manifest.files = claims[0..5];
    try t.expectError(error.InvalidOutputArtifacts, oracle.verifyOutputArtifacts(manifest, &actual, 900));
    manifest.files = &claims;
    manifest.self_hash_excluded = false;
    try t.expectError(error.InvalidOutputArtifacts, oracle.verifyOutputArtifacts(manifest, &actual, 900));
    manifest.self_hash_excluded = true;
    manifest.listed_bytes += 1;
    try t.expectError(error.OutputBudgetMismatch, oracle.verifyOutputArtifacts(manifest, &actual, 900));
    manifest.listed_bytes = 615;
    try t.expectError(error.OutputBudgetMismatch, oracle.verifyOutputArtifacts(manifest, &actual, 8 * 1024 * 1024));
}

// Metadata-only silence fixture, never offered as actual audio execution proof.
fn qualityFixture() !struct { normalized: oracle.QualityReport, encoded: oracle.QualityReport, binding: oracle.QualityBinding } {
    const policy_hash = try qualityPolicyHash(0.001);
    var normalized: oracle.QualityReport = .{
        .source_hash = @splat(1),
        .audio_hash = @splat(2),
        .policy_hash = oracle.expected_quality_policy_hash,
        .profile_hash = @splat(4),
        .effective_policy_hash = policy_hash,
        .measurement_frames = 384000,
        .completed_measurements = 0x3f,
        .loudness_state = .silence,
        .loudness_blocks = 77,
        .loop_present = 1,
        .loop = .{ .start = 0, .end = 384000 },
    };
    normalized.channel[0].speaker.mask_bit = 4;
    normalized.channel[0].speaker.loudness_weight = 1;
    normalized.channel[0].loop.state = .measured;
    normalized.channel[0].loop.window_frames = 256;
    var encoded = normalized;
    encoded.stage = .decoded_encoded;
    encoded.encoded_hash_present = 1;
    encoded.encoded_hash = @splat(5);
    encoded.audio_hash = @splat(6);
    return .{ .normalized = normalized, .encoded = encoded, .binding = .{
        .source_hash = @splat(1),
        .normalized_hash = @splat(2),
        .profile_hash = @splat(4),
        .encoded_hash = @splat(5),
        .decoded_hash = @splat(6),
        .frames = 384000,
    } };
}

test "V3 oracle complete quality reports and independent decoded hash are hard gates" {
    const fixture_value = try qualityFixture();
    try oracle.verifyQualityPair(fixture_value.normalized, fixture_value.encoded, fixture_value.binding);
    var encoded = fixture_value.encoded;
    encoded.completed_measurements &= ~@as(u32, 1);
    try t.expectError(error.MissingRequiredPass, oracle.verifyQualityPair(fixture_value.normalized, encoded, fixture_value.binding));
    encoded = fixture_value.encoded;
    encoded.failures = 1;
    try t.expectError(error.AudioQualityGateFailed, oracle.verifyQualityPair(fixture_value.normalized, encoded, fixture_value.binding));
    encoded = fixture_value.encoded;
    encoded.audio_hash[0] ^= 1;
    try t.expectError(error.EncodedPcmQualityHashMismatch, oracle.verifyQualityPair(fixture_value.normalized, encoded, fixture_value.binding));
    encoded = fixture_value.encoded;
    encoded.source_hash[0] ^= 1;
    try t.expectError(error.QualitySourceBindingMismatch, oracle.verifyQualityPair(fixture_value.normalized, encoded, fixture_value.binding));
}

test "V3 oracle nonzero raw lossy error is not an invented renderer acceptance gate" {
    const quality = try qualityFixture();
    try oracle.verifyQualityPair(quality.normalized, quality.encoded, quality.binding);
    var metrics: oracle.Metrics = .{
        .compared_samples = 200,
        .mismatched_samples = 0,
        .original_pcm_compared_samples = 200,
        .original_pcm_max_abs_error = 0.5,
        .original_pcm_rms_error = 0.1,
    };
    try oracle.verifyPcmAcceptance(metrics);
    metrics.mismatched_samples = 1;
    try t.expectError(error.PcmReferenceMismatch, oracle.verifyPcmAcceptance(metrics));
}

fn qualityPolicyHash(dc_limit: f64) ![32]u8 {
    const policy = .{
        .version = @as(u32, 1),
        .dc_absolute_maximum = @as(f64, dc_limit),
        .dc_severity = "warn",
        .normalized_true_peak_maximum_dbtp = @as(f64, 0),
        .normalized_true_peak_severity = "warn",
        .loop_window_frames = @as(u32, 256),
        .loop_seam_excess_maximum = @as(f64, 0.01),
        .loop_slope_excess_maximum = @as(f64, 0.02),
        .loop_dc_difference_maximum = @as(f64, 0.01),
        .loop_severity = "warn",
        .require_loop = false,
        .lufs_range = @as(?u8, null),
        .lufs_severity = "report_only",
        .require_lufs_range = false,
        .required_measurements = @as(u32, 31),
    };
    const bytes = try std.json.Stringify.valueAlloc(t.allocator, policy, .{});
    defer t.allocator.free(bytes);
    var policy_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &policy_hash, .{});
    return policy_hash;
}

test "V3 oracle rejects coherent fixed quality and import policy substitutions" {
    var quality = try qualityFixture();
    quality.normalized.policy_hash = @splat(9);
    quality.encoded.policy_hash = @splat(9);
    try t.expectError(error.FixedQualityPolicyMismatch, oracle.verifyQualityPair(quality.normalized, quality.encoded, quality.binding));
    quality = try qualityFixture();
    quality.normalized.policy.dc_absolute_maximum = 0.002;
    quality.encoded.policy.dc_absolute_maximum = 0.002;
    const changed_effective = try qualityPolicyHash(0.002);
    quality.normalized.effective_policy_hash = changed_effective;
    quality.encoded.effective_policy_hash = changed_effective;
    try t.expectError(error.FixedQualityPolicyMismatch, oracle.verifyQualityPair(quality.normalized, quality.encoded, quality.binding));
    const Policy = @typeInfo(@TypeOf(oracle.verifyImportPolicy)).@"fn".params[0].type.?;
    var imported: Policy = .{ .src_algorithm = 0x53424331, .coefficients_hash = oracle.expected_kernel_hash, .policy_hash = oracle.expected_import_policy_hash, .quality_policy_hash = oracle.expected_quality_policy_hash };
    try oracle.verifyImportPolicy(imported);
    imported.quality_policy_hash = @splat(9);
    try t.expectError(error.FixedImportPolicyMismatch, oracle.verifyImportPolicy(imported));
    imported.quality_policy_hash = oracle.expected_quality_policy_hash;
    imported.coefficients_hash = @splat(9);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("bugu-media-import-v1;rate=48000;SBC1-v1;canonical-f32le;source-origin-ties-even;no-normalization;no-channel-fold;");
    hash.update(&imported.coefficients_hash);
    imported.policy_hash = hash.finalResult();
    try t.expectError(error.FixedImportPolicyMismatch, oracle.verifyImportPolicy(imported));
}

test "V3 oracle fixed codec declaration and real packet geometry are independently pinned" {
    const Codec = @typeInfo(@TypeOf(oracle.verifyCodecProfile)).@"fn".params[0].type.?;
    const Info = @typeInfo(@TypeOf(oracle.verifyCodecProfile)).@"fn".params[1].type.?;
    const info: Info = .{ .input_rate_hint = 48000, .channels = 1, .layout = .mono, .channel_mask = 4, .pre_skip = 312, .output_gain_q8 = 0, .mapping_family = 0, .stream_count = 1, .coupled_count = 0, .channel_mapping = @splat(0), .stream_serial = 0x534d4501 };
    var codec: Codec = .{ .kind = .ogg_opus, .pre_skip = 312, .encoder_hash = oracle.expected_opus_profile_hash };
    try oracle.verifyCodecProfile(codec, info);
    try oracle.verifyCodecPacketGeometry(960, 160);
    // A substituted declaration does not become authority because all copies agree.
    codec.encoder_hash = @splat(9);
    try t.expectError(error.FixedCodecProfileMismatch, oracle.verifyCodecProfile(codec, info));
    codec.encoder_hash = oracle.expected_opus_profile_hash;
    codec.pre_skip += 1;
    try t.expectError(error.FixedCodecHeaderMismatch, oracle.verifyCodecProfile(codec, info));
    try t.expectError(error.FixedCodecPacketMismatch, oracle.verifyCodecPacketGeometry(480, 80));
    try t.expectError(error.FixedCodecPacketMismatch, oracle.verifyCodecPacketGeometry(960, 161));
}

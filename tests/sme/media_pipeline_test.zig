const std = @import("std");
const media = @import("sme-media-pipeline");
const compiler = @import("sme-compiler");
const s = @import("sme-bank").schema;
const importer = @import("sme-import");
const quality = @import("sme-audio-quality");
const opus = @import("sme-opus");
const indexer = @import("sme-stream-index");
const f = @import("sme-media-pipeline-fixtures");
const opus_f = @import("sme-opus-fixtures");
const a = std.testing.allocator;
const Source = struct { path: []const u8, bytes: []const u8 };
const Memory = struct {
    sources: []const Source,
    calls: usize = 0,
    fn resolver(self: *Memory) media.SourceResolver {
        return .{ .context = self, .read = read };
    }
    fn read(context: *anyopaque, allocator: std.mem.Allocator, source: compiler.SoundSource, limit: usize) media.Error![]u8 {
        const self: *Memory = @ptrCast(@alignCast(context));
        self.calls += 1;
        for (self.sources) |item| if (std.mem.eql(u8, item.path, source.path)) {
            if (item.bytes.len > limit) return error.ResourceLimitExceeded;
            return allocator.dupe(u8, item.bytes);
        };
        return error.SourceReadFailed;
    }
};
fn project(limit: u64, storage: s.Storage, emergency: bool, stereo: bool, stems: u32) !compiler.SourceAST {
    const source = try std.fmt.allocPrint(a,
        \\schema="bugu.music.source/v1"
        \\generation=1
        \\initial_state="idle"
        \\profile="test"
        \\required_capabilities=["core","streaming"]
        \\[[states]]
        \\id="idle"
        \\[[platforms]]
        \\id="test"
        \\resident_limit_bytes={d}
        \\profile_hash="1111111111111111111111111111111111111111111111111111111111111111"
        \\[[sounds]]
        \\id="stem"
        \\source="stem.wav"
        \\layout="{s}"
        \\channels={d}
        \\channel_mask={d}
        \\[[segments]]
        \\id="segment"
        \\storage="{s}"
        \\emergency={s}
        \\layers={{first=0,count={d}}}
        \\[[layers]]
        \\id="one"
        \\segment="segment"
        \\sound="stem"
        \\
    , .{ limit, if (stereo) "stereo" else "mono", @as(u16, if (stereo) 2 else 1), @as(u32, if (stereo) 3 else 4), @tagName(storage), if (emergency) "true" else "false", stems });
    defer a.free(source);
    if (stems == 1) return compiler.parse(a, source);
    const expanded = try std.mem.concat(a, u8, &.{
        source,
        \\[[layers]]
        \\id="two"
        \\segment="segment"
        \\sound="stem"
        \\
    });
    defer a.free(expanded);
    return compiler.parse(a, expanded);
}
fn pcmFromBank(ir: compiler.OwnedIR, sound: s.Sound) ![]f32 {
    const pcm = try a.alloc(f32, @intCast(sound.frames * sound.channels));
    for (pcm, 0..) |*sample, i| sample.* = @bitCast(std.mem.readInt(u32, ir.ir.tables.blob[@as(usize, @intCast(sound.blob_offset)) + i * 4 ..][0..4], .little));
    return pcm;
}
test "source WAV resident exact boundary yields real PCM provenance and complete quality" {
    var ast = try project(2400 * 4, .resident, false, false, 1);
    defer ast.deinit();
    var resolver: Memory = .{ .sources = &.{.{ .path = "stem.wav", .bytes = f.mono }} };
    var pipeline: media.Pipeline = .{ .resolver = resolver.resolver() };
    var result = try pipeline.compile(a, &ast);
    defer result.deinit();
    const sound = result.ir.tables.sounds[0];
    try std.testing.expectEqual(s.Storage.resident, sound.storage);
    try std.testing.expectEqual(@as(u64, 2400), sound.frames);
    try std.testing.expectEqual(@as(u64, 9600), sound.blob_length);
    try std.testing.expect(!result.storage_decisions[0].forced_streaming);
    try std.testing.expectEqual(@as(usize, 1), resolver.calls);
    const pcm = try pcmFromBank(result, sound);
    defer a.free(pcm);
    var imported = try importer.importWav(a, f.mono, .{});
    defer imported.deinit();
    try std.testing.expectEqualSlices(f32, imported.samples, pcm);
    try std.testing.expectEqualDeep(imported.report.source_hash, result.ir.tables.import_reports[0].source_hash);
    try std.testing.expectEqualDeep(imported.report.normalized_hash, sound.audio_hash);
    try std.testing.expectEqual(@as(usize, 1), result.ir.tables.quality_reports.len);
    try std.testing.expectEqual(quality.Stage.normalized, result.ir.tables.quality_reports[0].stage);
    try compiler.validateStorageDecisions(a, &ast, &result);
}
test "four bytes over limit performs actual Opus roundtrip index and bounded random seek" {
    var ast = try project(2400 * 4 - 4, .resident, false, false, 1);
    defer ast.deinit();
    var resolver: Memory = .{ .sources = &.{.{ .path = "stem.wav", .bytes = f.mono }} };
    const pipeline: media.Pipeline = .{ .resolver = resolver.resolver(), .seek_interval_frames = 480 };
    var result = try pipeline.compile(a, &ast);
    defer result.deinit();
    const sound = result.ir.tables.sounds[0];
    try std.testing.expectEqual(s.Storage.streaming, sound.storage);
    try std.testing.expect(result.storage_decisions[0].forced_streaming);
    const bytes = result.ir.tables.blob[@intCast(sound.blob_offset)..][0..@intCast(sound.blob_length)];
    try std.testing.expect(std.mem.startsWith(u8, bytes, "OggS"));
    try std.testing.expectEqualDeep(opus.profile.hash, result.ir.tables.codecs[0].encoder_hash);
    var decoded = try importer.importOpus(a, bytes, .{});
    defer decoded.deinit();
    try std.testing.expectEqual(sound.frames, decoded.frames);
    const q = result.ir.tables.quality_reports[sound.encoded_quality_report];
    try std.testing.expectEqual(quality.Stage.decoded_encoded, q.stage);
    try std.testing.expectEqualDeep(quality.hashPcm(decoded.samples), q.audio_hash);
    try std.testing.expectEqualDeep(sound.audio_hash, q.encoded_hash);
    var scan = try opus.inspect(a, bytes);
    defer scan.deinit();
    var decoder = try opus.Decoder.prepare(a, scan.info, opus.scanReader(&scan), scan.packets[2].byte_offset);
    defer decoder.deinit();
    var out: [37]f32 = undefined;
    for (result.ir.tables.seeks[sound.seeks.first..][0..sound.seeks.count]) |seek| {
        try decoder.seek(try indexer.recovery(seek, scan.info), seek.logical_frame);
        const n = try decoder.decode(&out);
        try std.testing.expectEqual(out.len, n.frames);
        for (out, 0..) |sample, i| try std.testing.expectApproxEqAbs(decoded.samples[@as(usize, @intCast(seek.logical_frame)) + i], sample, 0.0002);
    }
    var again = try pipeline.compile(a, &ast);
    defer again.deinit();
    try std.testing.expectEqualSlices(u8, result.ir.tables.blob, again.ir.tables.blob);
    try std.testing.expectEqualDeep(result.ir.tables.quality_reports, again.ir.tables.quality_reports);
    try std.testing.expectEqualDeep(result.ir.tables.seeks, again.ir.tables.seeks);
}
test "segment resident size sums all stems and explicit emergency cannot stream" {
    var ast = try project(9600, .resident, false, false, 2);
    defer ast.deinit();
    var resolver: Memory = .{ .sources = &.{.{ .path = "stem.wav", .bytes = f.mono }} };
    const pipeline: media.Pipeline = .{ .resolver = resolver.resolver() };
    var result = try pipeline.compile(a, &ast);
    defer result.deinit();
    try std.testing.expectEqual(@as(u64, 19200), result.storage_decisions[0].decoded_bytes);
    try std.testing.expect(result.storage_decisions[0].forced_streaming);
    @constCast(ast.tables.segments)[0].emergency = 1;
    try std.testing.expectError(error.EmergencyMustBeResident, pipeline.compile(a, &ast));
    @constCast(ast.tables.platforms)[0].resident_limit_bytes = 19200;
    @constCast(ast.tables.segments)[0].storage = .streaming;
    try std.testing.expectError(error.EmergencyMustBeResident, pipeline.compile(a, &ast));
}
test "source Opus bytes are reused after full decode and both quality stages" {
    var ast = try project(9600, .streaming, false, false, 1);
    defer ast.deinit();
    var resolver: Memory = .{ .sources = &.{.{ .path = "stem.wav", .bytes = opus_f.cases[0].encoded }} };
    const pipeline: media.Pipeline = .{ .resolver = resolver.resolver() };
    var result = try pipeline.compile(a, &ast);
    defer result.deinit();
    try std.testing.expectEqualSlices(u8, opus_f.cases[0].encoded, result.ir.tables.blob);
    try std.testing.expectEqualDeep(s.zero_hash, result.ir.tables.codecs[0].encoder_hash);
    try std.testing.expectEqualDeep(result.ir.tables.import_reports[0].source_hash, result.ir.tables.sounds[0].audio_hash);
    try std.testing.expectEqual(@as(usize, 2), result.ir.tables.quality_reports.len);
    try std.testing.expectEqualDeep(result.ir.tables.quality_reports[0].audio_hash, result.ir.tables.quality_reports[1].audio_hash);
}
test "source SRC markers loops cues and anchors share rational original-frame mapping" {
    var ast = try project(9600, .resident, false, false, 1);
    defer ast.deinit();
    const arena = ast.arena.allocator();
    const cues = try arena.alloc(s.Cue, 1);
    cues[0] = .{};
    ast.tables.cues = cues;
    const anchors = try arena.alloc(s.Anchor, 1);
    anchors[0] = .{};
    ast.tables.anchors = anchors;
    const markers = [_]importer.Marker{ .{ .id = 5, .kind = .cue, .frame = 1103 }, .{ .id = 6, .kind = .anchor, .frame = 2205 } };
    var resolver: Memory = .{ .sources = &.{.{ .path = "stem.wav", .bytes = f.src44100 }} };
    const pipeline: media.Pipeline = .{ .resolver = resolver.resolver(), .sound_options = &.{.{ .sound = 0, .import = .{ .markers = &markers, .loop = .{ .start = 0, .end = 2205 } }, .marker_targets = &.{ .{ .id = 5, .target = .{ .cue = 0 } }, .{ .id = 6, .target = .{ .anchor = 0 } } } }} };
    var result = try pipeline.compile(a, &ast);
    defer result.deinit();
    try std.testing.expectEqual(@as(u64, 2400), result.ir.tables.sounds[0].frames);
    try std.testing.expectEqual(try importer.remapFrame(1103, 44100), result.ir.tables.cues[0].frame);
    try std.testing.expectEqual(@as(u64, 2400), result.ir.tables.anchors[0].frame);
    try std.testing.expectEqual(@as(u64, 2400), result.ir.tables.segments[0].loop_end);
    try std.testing.expectEqual(@as(usize, 4), result.ir.tables.remaps.len);
    try std.testing.expectEqual(@as(u32, 44100), result.ir.tables.import_reports[0].source_sample_rate);
}
test "effective quality warnings propagate while required missing loudness and loops fail" {
    var ast = try project(9600, .resident, false, false, 1);
    defer ast.deinit();
    var resolver: Memory = .{ .sources = &.{.{ .path = "stem.wav", .bytes = f.dc }} };
    var pipeline: media.Pipeline = .{ .resolver = resolver.resolver() };
    var result = try pipeline.compile(a, &ast);
    defer result.deinit();
    try std.testing.expect(result.ir.tables.quality_reports[0].warnings & quality.issueBit(.dc_offset) != 0);
    pipeline.sound_options = &.{.{ .sound = 0, .policy = .{ .dc_severity = .fail } }};
    try std.testing.expectError(error.AudioQualityGateFailed, pipeline.compile(a, &ast));
    pipeline.sound_options = &.{.{ .sound = 0, .policy = .{ .require_lufs_range = true, .lufs_range = .{ .minimum = -30, .maximum = -5 }, .lufs_severity = .fail } }};
    try std.testing.expectError(error.AudioQualityGateFailed, pipeline.compile(a, &ast));
    resolver.sources = &.{.{ .path = "stem.wav", .bytes = f.short }};
    pipeline.sound_options = &.{.{ .sound = 0, .policy = .{ .require_loop = true } }};
    try std.testing.expectError(error.AudioQualityGateFailed, pipeline.compile(a, &ast));
}
test "invalid source corrupt trimmed packet layout mismatch and budgets fail without fake media" {
    var ast = try project(9600, .resident, false, false, 1);
    defer ast.deinit();
    var resolver: Memory = .{ .sources = &.{.{ .path = "stem.wav", .bytes = "not an audio stream" }} };
    var pipeline: media.Pipeline = .{ .resolver = resolver.resolver() };
    try std.testing.expectError(error.UnsupportedSourceFormat, pipeline.compile(a, &ast));
    resolver.sources = &.{.{ .path = "stem.wav", .bytes = f.stereo }};
    try std.testing.expectError(error.MisalignedStems, pipeline.compile(a, &ast));
    resolver.sources = &.{.{ .path = "stem.wav", .bytes = f.mono }};
    pipeline.limits.source_bytes = 8;
    try std.testing.expectError(error.ResourceLimitExceeded, pipeline.compile(a, &ast));
    pipeline.limits = .{};
    pipeline.limits.normalized_samples = 100;
    try std.testing.expectError(error.ResourceLimitExceeded, pipeline.compile(a, &ast));
    pipeline.limits = .{};
    const malformed = try opus_f.malformedFullyTrimmedTail(a);
    defer a.free(malformed);
    resolver.sources = &.{.{ .path = "stem.wav", .bytes = malformed }};
    try std.testing.expectError(error.DecodeFailure, pipeline.compile(a, &ast));
}
test "provider contexts are independent and registration never replaces existing provider" {
    var ast = try project(9600, .resident, false, false, 1);
    defer ast.deinit();
    var one: Memory = .{ .sources = &.{.{ .path = "stem.wav", .bytes = f.mono }} };
    var two: Memory = .{ .sources = &.{.{ .path = "stem.wav", .bytes = f.dc }} };
    var p1: media.Pipeline = .{ .resolver = one.resolver() };
    var p2: media.Pipeline = .{ .resolver = two.resolver() };
    var r1: compiler.Registry = .{};
    var r2: compiler.Registry = .{};
    try r1.registerMediaProviderContext(p1.provider());
    try r2.registerMediaProviderContext(p2.provider());
    try std.testing.expectError(error.DuplicatePass, r1.registerMediaProviderContext(p2.provider()));
    var result1 = try r1.media_provider_context.?.compile(r1.media_provider_context.?.context, a, &ast);
    defer result1.deinit();
    var result2 = try r2.media_provider_context.?.compile(r2.media_provider_context.?.context, a, &ast);
    defer result2.deinit();
    try std.testing.expectEqual(@as(usize, 1), one.calls);
    try std.testing.expectEqual(@as(usize, 1), two.calls);
    try std.testing.expect(!std.mem.eql(u8, &result1.ir.tables.sounds[0].audio_hash, &result2.ir.tables.sounds[0].audio_hash));
    const provider = struct {
        fn unavailable(_: std.mem.Allocator, _: *const compiler.SourceAST) compiler.CompileError!compiler.OwnedIR {
            return error.MissingRequiredPass;
        }
    }.unavailable;
    try std.testing.expectError(error.DuplicatePass, r1.registerMediaProvider(provider));
    var legacy: compiler.Registry = .{};
    try legacy.registerMediaProvider(provider);
    try std.testing.expectError(error.DuplicatePass, legacy.registerMediaProviderContext(p1.provider()));
}
test "directory resolver reads actual scoped file and rejects traversal absolute and symlink escapes" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "stem.wav", .data = f.mono });
    var resolver: media.DirectoryResolver = .{ .io = io, .dir = tmp.dir };
    const reader = resolver.resolver();
    const bytes = try reader.read(reader.context, a, .{ .sound = 0, .path = "stem.wav" }, f.mono.len);
    defer a.free(bytes);
    try std.testing.expectEqualSlices(u8, f.mono, bytes);
    try std.testing.expectError(error.ResourceLimitExceeded, reader.read(reader.context, a, .{ .sound = 0, .path = "stem.wav" }, 8));
    for ([_][]const u8{ "../stem.wav", "/tmp/stem.wav", "C:/stem.wav", "a/../stem.wav", "a\\stem.wav" }) |path| try std.testing.expectError(error.UnsafeSourcePath, reader.read(reader.context, a, .{ .sound = 0, .path = path }, f.mono.len));
    try tmp.dir.symLink(io, "stem.wav", "link.wav", .{});
    try std.testing.expectError(error.SourceReadFailed, reader.read(reader.context, a, .{ .sound = 0, .path = "link.wav" }, f.mono.len));
    try tmp.dir.createDir(io, "real-dir", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "real-dir/stem.wav", .data = f.mono });
    const nested = try reader.read(reader.context, a, .{ .sound = 0, .path = "real-dir/stem.wav" }, f.mono.len);
    defer a.free(nested);
    try std.testing.expectEqualSlices(u8, f.mono, nested);
    try tmp.dir.symLink(io, "real-dir", "linked-dir", .{ .is_directory = true });
    try std.testing.expectError(error.SourceReadFailed, reader.read(reader.context, a, .{ .sound = 0, .path = "linked-dir/stem.wav" }, f.mono.len));
}
test "resident source Opus retains post-encoding quality and original-byte provenance" {
    var ast = try project(16 * 1024 * 1024, .resident, false, false, 1);
    defer ast.deinit();
    var resolver: Memory = .{ .sources = &.{.{ .path = "stem.wav", .bytes = opus_f.cases[0].encoded }} };
    const pipeline: media.Pipeline = .{ .resolver = resolver.resolver() };
    var result = try pipeline.compile(a, &ast);
    defer result.deinit();
    const sound = result.ir.tables.sounds[0];
    try std.testing.expectEqual(s.Storage.resident, sound.storage);
    const q = result.ir.tables.quality_reports[sound.encoded_quality_report];
    try std.testing.expectEqual(quality.Stage.decoded_encoded, q.stage);
    try std.testing.expectEqualDeep(sound.normalized_hash, q.audio_hash);
    try std.testing.expectEqualDeep(result.ir.tables.import_reports[sound.import_report].source_hash, q.encoded_hash);
}
test "registry dispatch reaches explicit media context and preserves actionable failure" {
    var ast = try project(9600, .resident, false, false, 1);
    defer ast.deinit();
    var resolver: Memory = .{ .sources = &.{.{ .path = "stem.wav", .bytes = "invalid" }} };
    var pipeline: media.Pipeline = .{ .resolver = resolver.resolver() };
    var registry: compiler.Registry = .{};
    try registry.registerMediaProviderContext(pipeline.provider());
    try std.testing.expectError(error.UnsupportedSourceFormat, registry.compileAST(a, &ast));
    try std.testing.expectEqual(@as(usize, 1), resolver.calls);
}
test "legal explicit WAVE layout preserves all resident channels and rejects unsupported streaming" {
    var ast = try project(2400 * 3 * 4, .resident, false, false, 1);
    defer ast.deinit();
    @constCast(ast.tables.sounds)[0].layout = .explicit_mask;
    @constCast(ast.tables.sounds)[0].channels = 3;
    @constCast(ast.tables.sounds)[0].channel_mask = 7;
    var resolver: Memory = .{ .sources = &.{.{ .path = "stem.wav", .bytes = f.explicit3 }} };
    const pipeline: media.Pipeline = .{ .resolver = resolver.resolver() };
    var result = try pipeline.compile(a, &ast);
    defer result.deinit();
    const sound = result.ir.tables.sounds[0];
    try std.testing.expectEqual(s.Layout.explicit_mask, sound.layout);
    try std.testing.expectEqual(@as(u16, 3), sound.channels);
    try std.testing.expectEqual(@as(u32, 7), sound.channel_mask);
    try std.testing.expectEqual(@as(u64, 2400 * 3 * 4), sound.blob_length);
    try std.testing.expectEqual(@as(u32, 7), result.ir.tables.quality_reports[0].channel_mask);
    @constCast(ast.tables.platforms)[0].resident_limit_bytes -= 4;
    try std.testing.expectError(error.UnsupportedChannels, pipeline.compile(a, &ast));
}
test "named multichannel WAV forced streaming retains duration mask and actual encoded quality" {
    const imported_f = @import("sme-import-fixtures");
    const layouts = [_]s.Layout{ .mono, .stereo, .surround_5_1, .surround_7_1 };
    const masks = [_]u32{ 4, 3, 0x3f, 0x63f };
    for (imported_f.cases[4..8], layouts, masks) |fixture, layout, mask| {
        var ast = try project(4, .resident, false, false, 1);
        defer ast.deinit();
        const sound = &@constCast(ast.tables.sounds)[0];
        sound.layout = layout;
        sound.channels = fixture.channels;
        sound.channel_mask = mask;
        var resolver: Memory = .{ .sources = &.{.{ .path = "stem.wav", .bytes = fixture.bytes }} };
        const pipeline: media.Pipeline = .{ .resolver = resolver.resolver() };
        var result = try pipeline.compile(a, &ast);
        defer result.deinit();
        const actual = result.ir.tables.sounds[0];
        try std.testing.expectEqual(layout, actual.layout);
        try std.testing.expectEqual(fixture.target_frames, actual.frames);
        try std.testing.expectEqual(@as(u16, fixture.channels), actual.channels);
        try std.testing.expectEqual(mask, actual.channel_mask);
        const q = result.ir.tables.quality_reports[actual.encoded_quality_report];
        try std.testing.expectEqual(layout, q.layout);
        try std.testing.expectEqual(mask, q.channel_mask);
        try std.testing.expectEqual(quality.Stage.decoded_encoded, q.stage);
    }
}
test "shared sound incompatible storage reports source and both conflicting segments" {
    var ast = try project(9600, .resident, false, false, 1);
    defer ast.deinit();
    const arena = ast.arena.allocator();
    const segments = try arena.alloc(s.Segment, 2);
    segments[0] = ast.tables.segments[0];
    segments[1] = segments[0];
    segments[1].key.id = 5;
    segments[1].storage = .streaming;
    segments[1].layers.first = 1;
    const layers = try arena.alloc(s.Layer, 2);
    layers[0] = ast.tables.layers[0];
    layers[1] = layers[0];
    layers[1].segment = 1;
    layers[1].key.id = 6;
    ast.tables.segments = segments;
    ast.tables.layers = layers;
    var resolver: Memory = .{ .sources = &.{.{ .path = "stem.wav", .bytes = f.mono }} };
    var diagnostic: media.ConflictDiagnostic = undefined;
    const pipeline: media.Pipeline = .{ .resolver = resolver.resolver(), .storage_conflict = &diagnostic };
    try std.testing.expectError(error.InvalidStorageDecision, pipeline.compile(a, &ast));
    try std.testing.expectEqual(ast.tables.sounds[0].key.id, diagnostic.sound_id);
    try std.testing.expectEqual(segments[0].key.id, diagnostic.first_segment_id);
    try std.testing.expectEqual(segments[1].key.id, diagnostic.second_segment_id);
}
fn allocationExercise(allocator: std.mem.Allocator) !void {
    var ast = try project(9600, .resident, false, false, 1);
    defer ast.deinit();
    var resolver: Memory = .{ .sources = &.{.{ .path = "stem.wav", .bytes = f.short }} };
    const pipeline: media.Pipeline = .{ .resolver = resolver.resolver() };
    var result = try pipeline.compile(allocator, &ast);
    defer result.deinit();
}
test "every injected resident pipeline allocation failure frees owned source and tables" {
    try std.testing.checkAllAllocationFailures(a, allocationExercise, .{});
}
test "actual typed import records retain format loop marker provenance and reject tampering" {
    const bank = @import("sme-bank");
    var ast = try project(9600, .resident, false, false, 1);
    defer ast.deinit();
    var resolver: Memory = .{ .sources = &.{.{ .path = "stem.wav", .bytes = f.src44100 }} };
    const pipeline: media.Pipeline = .{ .resolver = resolver.resolver(), .sound_options = &.{.{ .sound = 0, .import = .{ .loop = .{ .start = 0, .end = 2205, .play_count = 3 }, .markers = &.{.{ .id = 77, .kind = .cue, .frame = 1103 }} } }} };
    var result = try pipeline.compile(a, &ast);
    defer result.deinit();
    const report = result.ir.tables.import_reports[0];
    const policy = result.ir.tables.import_policies[0];
    const remaps = result.ir.tables.remaps[report.remaps.first..][0..report.remaps.count];
    try bank.validateImportRecord(a, report, policy, remaps);
    try std.testing.expectEqual(s.AudioSourceFormat.wav_integer, report.source_format);
    try std.testing.expectEqual(@as(u8, 0), report.bypass);
    try std.testing.expectEqual(@as(u8, 1), report.loop_present);
    try std.testing.expectEqual(@as(u32, 3), report.loop_play_count);
    try std.testing.expectEqual(@as(u64, 2205), report.source_loop_end);
    try std.testing.expectEqual(@as(u64, 2400), report.target_loop_end);
    try std.testing.expectEqual(@as(u64, 77), remaps[0].marker_id);
    try std.testing.expectEqual(s.RemapKind.cue, remaps[0].kind);
    try std.testing.expectEqual(s.RemapKind.loop_start, remaps[1].kind);
    try std.testing.expectEqual(s.RemapKind.loop_end, remaps[2].kind);
    var changed = report;
    changed.bypass = 1;
    try std.testing.expectError(error.AudioReportMismatch, bank.validateImportRecord(a, changed, policy, remaps));
    changed = report;
    changed.target_loop_end -= 1;
    try std.testing.expectError(error.AudioReportMismatch, bank.validateImportRecord(a, changed, policy, remaps));
    changed = report;
    changed.opus_input_rate_hint_present = 1;
    try std.testing.expectError(error.AudioReportMismatch, bank.validateImportRecord(a, changed, policy, remaps));
    changed = report;
    changed.layout = .stereo;
    try std.testing.expectError(error.InvalidRecord, bank.validateImportRecord(a, changed, policy, remaps));
    changed = report;
    changed.source_format = .ogg_opus;
    try std.testing.expectError(error.AudioReportMismatch, bank.validateImportRecord(a, changed, policy, remaps));
    changed = report;
    changed.loop_present = 0;
    try std.testing.expectError(error.AudioReportMismatch, bank.validateImportRecord(a, changed, policy, remaps));
    const altered = try a.dupe(s.Remap, remaps);
    defer a.free(altered);
    altered[2].kind = .loop_start;
    try std.testing.expectError(error.AudioReportMismatch, bank.validateImportRecord(a, report, policy, altered));
    altered[2] = remaps[2];
    altered[1].kind = .cue;
    try std.testing.expectError(error.AudioReportMismatch, bank.validateImportRecord(a, report, policy, altered));
    altered[1] = remaps[1];
    altered[1].marker_id = 9;
    try std.testing.expectError(error.AudioReportMismatch, bank.validateImportRecord(a, report, policy, altered));
}
test "actual media with prevalidated musical tables builds and reloads resident and streaming bank" {
    const bank = @import("sme-bank");
    for ([_]u64{ 9600, 9596 }) |limit| {
        var ast = try compiler.parse(a, f.static_musical_project);
        defer ast.deinit();
        @constCast(ast.tables.platforms)[0].resident_limit_bytes = limit;
        if (limit == 9600) ast.metadata.required_capabilities &= ~s.bit(.streaming);
        var resolver: Memory = .{ .sources = &.{.{ .path = "stem.wav", .bytes = f.mono }} };
        var pipeline: media.Pipeline = .{ .resolver = resolver.resolver() };
        var registry: compiler.Registry = .{};
        try registry.registerMediaProviderContext(pipeline.provider());
        // No fake tempo/selection/bus pass and no fixture-backed production provider.
        try std.testing.expectError(error.MissingRequiredPass, registry.compileAST(a, &ast));
        try std.testing.expectEqual(@as(usize, 0), resolver.calls);
        var result = try pipeline.compile(a, &ast);
        defer result.deinit();
        const bytes = try bank.build(a, result.ir);
        defer a.free(bytes);
        var loaded = try bank.MusicBank.load(a, bytes);
        defer loaded.deinit();
        try std.testing.expectEqualDeep(result.ir.tables.sounds, loaded.tables.sounds);
        try std.testing.expectEqualDeep(result.ir.tables.import_reports, loaded.tables.import_reports);
        try std.testing.expectEqualDeep(result.ir.tables.quality_reports, loaded.tables.quality_reports);
        try std.testing.expectEqualSlices(u8, result.ir.tables.blob, loaded.tables.blob);
        if (limit < 9600) {
            const q = &@constCast(result.ir.tables.quality_reports)[result.ir.tables.sounds[0].encoded_quality_report];
            q.encoded_hash[0] ^= 1;
            try std.testing.expectError(error.AudioReportMismatch, bank.build(a, result.ir));
            q.encoded_hash[0] ^= 1;
        }
        const q = &@constCast(result.ir.tables.quality_reports)[0];
        q.source_hash[0] ^= 1;
        try std.testing.expectError(error.AudioReportMismatch, bank.build(a, result.ir));
        q.source_hash[0] ^= 1;
    }
}
test "authoring observer receives exact failed measurements without accepting the asset" {
    const Observer = struct {
        calls: usize = 0,
        sound_id: u64 = 0,
        report: ?quality.Report = null,
        fn receive(ctx: *anyopaque, id: u64, report: quality.Report) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            self.sound_id = id;
            self.report = report;
        }
    };
    var ast = try project(9600, .resident, false, false, 1);
    defer ast.deinit();
    var resolver: Memory = .{ .sources = &.{.{ .path = "stem.wav", .bytes = f.dc }} };
    var observer: Observer = .{};
    const pipeline: media.Pipeline = .{ .resolver = resolver.resolver(), .sound_options = &.{.{ .sound = 0, .policy = .{ .dc_severity = .fail } }}, .quality_observer = .{ .context = &observer, .report = Observer.receive } };
    try std.testing.expectError(error.AudioQualityGateFailed, pipeline.compile(a, &ast));
    try std.testing.expectEqual(@as(usize, 1), observer.calls);
    try std.testing.expectEqual(ast.tables.sounds[0].key.id, observer.sound_id);
    try std.testing.expectEqual(quality.Verdict.fail, observer.report.?.verdict);
    try std.testing.expect(observer.report.?.failures & quality.issueBit(.dc_offset) != 0);
    try std.testing.expect(observer.report.?.channel[0].dc > 0.029);
}
test "resident source Opus bank reload authenticates source encoding quality provenance" {
    const bank = @import("sme-bank");
    var ast = try compiler.parse(a, f.static_musical_project);
    defer ast.deinit();
    @constCast(ast.tables.platforms)[0].resident_limit_bytes = 9596;
    var resolver: Memory = .{ .sources = &.{.{ .path = "stem.wav", .bytes = f.mono }} };
    const pipeline: media.Pipeline = .{ .resolver = resolver.resolver() };
    var encoded = try pipeline.compile(a, &ast);
    defer encoded.deinit();
    resolver.sources = &.{.{ .path = "stem.wav", .bytes = encoded.ir.tables.blob }};
    @constCast(ast.tables.platforms)[0].resident_limit_bytes = 9600;
    ast.metadata.required_capabilities &= ~s.bit(.streaming);
    var resident = try pipeline.compile(a, &ast);
    defer resident.deinit();
    const bytes = try bank.build(a, resident.ir);
    defer a.free(bytes);
    var loaded = try bank.MusicBank.load(a, bytes);
    defer loaded.deinit();
    const sound = loaded.tables.sounds[0];
    try std.testing.expectEqual(s.Storage.resident, sound.storage);
    const imported = loaded.tables.import_reports[sound.import_report];
    try std.testing.expectEqual(s.AudioSourceFormat.ogg_opus, imported.source_format);
    try std.testing.expectEqual(@as(u8, 1), imported.opus_input_rate_hint_present);
    try std.testing.expectEqual(@as(u32, 48000), imported.opus_input_rate_hint);
    const quality_record = &@constCast(resident.ir.tables.quality_reports)[sound.encoded_quality_report];
    quality_record.encoded_hash[0] ^= 1;
    try std.testing.expectError(error.AudioReportMismatch, bank.build(a, resident.ir));
    quality_record.encoded_hash[0] ^= 1;
    try std.testing.expectEqualDeep(imported.source_hash, quality_record.encoded_hash);
    try std.testing.expectEqualDeep(sound.normalized_hash, quality_record.audio_hash);
}

fn addSecondSound(ast: *compiler.SourceAST) !void {
    const arena = ast.arena.allocator();
    const sounds = try arena.alloc(s.Sound, 2);
    sounds[0] = ast.tables.sounds[0];
    sounds[1] = sounds[0];
    sounds[1].key.id = 123;
    const sources = try arena.alloc(compiler.SoundSource, 2);
    sources[0] = ast.sound_sources[0];
    sources[1] = .{ .sound = 1, .path = "second.wav" };
    const segments = try arena.alloc(s.Segment, 2);
    segments[0] = ast.tables.segments[0];
    segments[1] = segments[0];
    segments[1].key.id = 456;
    segments[1].layers.first = 1;
    const layers = try arena.alloc(s.Layer, 2);
    layers[0] = ast.tables.layers[0];
    layers[1] = layers[0];
    layers[1].key.id = 789;
    layers[1].segment = 1;
    layers[1].sound = 1;
    ast.tables.sounds = sounds;
    ast.sound_sources = sources;
    ast.tables.segments = segments;
    ast.tables.layers = layers;
}

test "table-full remaps followed by empty range is valid" {
    var ast = try project(9600, .resident, false, false, 1);
    defer ast.deinit();
    try addSecondSound(&ast);
    @constCast(ast.tables.platforms)[0].max_table_records = 16;
    var markers: [16]importer.Marker = undefined;
    for (&markers, 0..) |*m, i| m.* = .{ .id = i, .kind = .cue, .frame = i };
    var resolver: Memory = .{ .sources = &.{ .{ .path = "stem.wav", .bytes = f.mono }, .{ .path = "second.wav", .bytes = f.mono } } };
    const pipeline: media.Pipeline = .{ .resolver = resolver.resolver(), .sound_options = &.{.{ .sound = 0, .import = .{ .markers = &markers } }} };
    var result = try pipeline.compile(a, &ast);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 16), result.ir.tables.remaps.len);
    try std.testing.expectEqual(@as(u32, 0), result.ir.tables.import_reports[1].remaps.count);
}
test "duplicate marker identities rejected by new import helper" {
    var ast = try project(9600, .resident, false, false, 1);
    defer ast.deinit();
    var resolver: Memory = .{ .sources = &.{.{ .path = "stem.wav", .bytes = f.mono }} };
    const pipeline: media.Pipeline = .{ .resolver = resolver.resolver(), .sound_options = &.{.{ .sound = 0, .import = .{ .markers = &.{ .{ .id = 1, .kind = .cue, .frame = 10 }, .{ .id = 2, .kind = .cue, .frame = 20 } } } }} };
    var result = try pipeline.compile(a, &ast);
    defer result.deinit();
    @constCast(result.ir.tables.remaps)[1].marker_id = 1;
    try std.testing.expectError(error.AudioReportMismatch, compiler.bank.validateImportRecord(a, result.ir.tables.import_reports[0], result.ir.tables.import_policies[0], result.ir.tables.remaps));
}

const DenseBindings = struct {
    ast: compiler.SourceAST,
    markers: []importer.Marker,
    targets: []media.MarkerTarget,
    fn init(count: usize) !DenseBindings {
        std.debug.assert(std.math.isPowerOfTwo(count));
        var ast = try project(9600, .resident, false, false, 1);
        errdefer ast.deinit();
        const arena = ast.arena.allocator();
        const cues = try arena.alloc(s.Cue, count);
        @memset(cues, .{});
        ast.tables.cues = cues;
        const anchors = try arena.alloc(s.Anchor, 1);
        anchors[0] = .{};
        ast.tables.anchors = anchors;
        const markers = try arena.alloc(importer.Marker, count + 1);
        const targets = try arena.alloc(media.MarkerTarget, count + 1);
        for (markers[0..count], 0..) |*marker, i| {
            // ID order, binding order and destination order are all different.
            marker.* = .{ .id = std.math.maxInt(u64) - (i * 257) % count, .kind = .cue, .frame = i % 90 };
            targets[(i * 17) % count] = .{ .id = marker.id, .target = .{ .cue = @intCast(count - 1 - i) } };
        }
        markers[count] = .{ .id = 0, .kind = .anchor, .frame = 31 };
        targets[count] = .{ .id = 0, .target = .{ .anchor = 0 } };
        return .{ .ast = ast, .markers = markers, .targets = targets };
    }
    fn deinit(self: *DenseBindings) void {
        self.ast.deinit();
    }
};

test "dense marker indexes preserve authored remap order and tagged destination mapping" {
    const count = 8192;
    var dense = try DenseBindings.init(count);
    defer dense.deinit();
    const markers_before = try a.dupe(importer.Marker, dense.markers);
    defer a.free(markers_before);
    const targets_before = try a.dupe(media.MarkerTarget, dense.targets);
    defer a.free(targets_before);
    var resolver: Memory = .{ .sources = &.{.{ .path = "stem.wav", .bytes = f.short }} };
    const pipeline: media.Pipeline = .{ .resolver = resolver.resolver(), .sound_options = &.{.{ .sound = 0, .import = .{ .markers = dense.markers }, .marker_targets = dense.targets }} };
    var result = try pipeline.compile(a, &dense.ast);
    defer result.deinit();
    try std.testing.expectEqual(count + 1, result.ir.tables.remaps.len);
    for (result.ir.tables.remaps, markers_before) |remap, marker| {
        try std.testing.expectEqual(marker.id, remap.marker_id);
        try std.testing.expectEqual(marker.frame, remap.source_frame);
        try std.testing.expectEqual(marker.frame, remap.target_frame);
        try std.testing.expectEqual(@intFromEnum(marker.kind), @intFromEnum(remap.kind));
    }
    for (0..count) |i| try std.testing.expectEqual(@as(u64, i % 90), result.ir.tables.cues[count - 1 - i].frame);
    // Cue 0 and anchor 0 are distinct keys, never a duplicate destination.
    try std.testing.expectEqual(@as(u64, 31), result.ir.tables.anchors[0].frame);
    try std.testing.expectEqualDeep(markers_before, dense.markers);
    try std.testing.expectEqualDeep(targets_before, dense.targets);
}

fn bindingAllocationExercise(allocator: std.mem.Allocator, ast: *const compiler.SourceAST, pipeline: *const media.Pipeline) !void {
    var result = try pipeline.compile(allocator, ast);
    defer result.deinit();
}
test "marker binding scratch and sound option index free every injected allocation failure" {
    var dense = try DenseBindings.init(128);
    defer dense.deinit();
    var resolver: Memory = .{ .sources = &.{.{ .path = "stem.wav", .bytes = f.short }} };
    const pipeline: media.Pipeline = .{ .resolver = resolver.resolver(), .sound_options = &.{.{ .sound = 0, .import = .{ .markers = dense.markers }, .marker_targets = dense.targets }} };
    try std.testing.checkAllAllocationFailures(a, bindingAllocationExercise, .{ &dense.ast, &pipeline });
}
test "sorted marker validation keeps duplicate ID destination missing ID and kind errors" {
    var dense = try DenseBindings.init(16);
    defer dense.deinit();
    var resolver: Memory = .{ .sources = &.{.{ .path = "stem.wav", .bytes = f.short }} };
    const pipeline: media.Pipeline = .{ .resolver = resolver.resolver(), .sound_options = &.{.{ .sound = 0, .import = .{ .markers = dense.markers }, .marker_targets = dense.targets }} };
    const saved = dense.targets[0];
    dense.targets[0].id = dense.targets[15].id;
    try std.testing.expectError(error.DuplicateField, pipeline.compile(a, &dense.ast));
    try std.testing.expectEqual(@as(usize, 0), resolver.calls);
    dense.targets[0] = saved;
    dense.targets[0].target = dense.targets[15].target;
    try std.testing.expectError(error.DuplicateField, pipeline.compile(a, &dense.ast));
    try std.testing.expectEqual(@as(usize, 0), resolver.calls);
    dense.targets[0] = saved;
    dense.targets[0].id = 1;
    try std.testing.expectError(error.InvalidReference, pipeline.compile(a, &dense.ast));
    dense.targets[0] = saved;
    // Swap existing cue/anchor destinations, preserving unique keys and IDs.
    dense.targets[0].target = .{ .anchor = 0 };
    dense.targets[16].target = saved.target;
    try std.testing.expectError(error.InvalidReference, pipeline.compile(a, &dense.ast));
}
test "duplicate sound options use bounded direct index before source IO" {
    var ast = try project(9600, .resident, false, false, 1);
    defer ast.deinit();
    try addSecondSound(&ast);
    var resolver: Memory = .{ .sources = &.{ .{ .path = "stem.wav", .bytes = f.short }, .{ .path = "second.wav", .bytes = f.short } } };
    const pipeline: media.Pipeline = .{ .resolver = resolver.resolver(), .sound_options = &.{ .{ .sound = 1 }, .{ .sound = 1 } } };
    try std.testing.expectError(error.DuplicateField, pipeline.compile(a, &ast));
    try std.testing.expectEqual(@as(usize, 0), resolver.calls);
}

fn wavWithCues(bytes: []const u8, count: u32) ![]u8 {
    const payload_len = 4 + @as(usize, count) * 24;
    const result = try a.alloc(u8, bytes.len + 8 + payload_len);
    @memcpy(result[0..bytes.len], bytes);
    @memset(result[bytes.len..], 0);
    std.mem.writeInt(u32, result[4..8], @intCast(result.len - 8), .little);
    @memcpy(result[bytes.len..][0..4], "cue ");
    std.mem.writeInt(u32, result[bytes.len + 4 ..][0..4], @intCast(payload_len), .little);
    std.mem.writeInt(u32, result[bytes.len + 8 ..][0..4], count, .little);
    for (0..count) |i| {
        const cue = result[bytes.len + 12 + i * 24 ..][0..24];
        std.mem.writeInt(u32, cue[0..4], @intCast(i), .little);
        @memcpy(cue[8..12], "data");
        std.mem.writeInt(u32, cue[20..24], @intCast(i % 90), .little);
    }
    return result;
}
test "authored aggregate remap budget fails before any source read" {
    var ast = try project(9600, .resident, false, false, 1);
    defer ast.deinit();
    try addSecondSound(&ast);
    @constCast(ast.tables.platforms)[0].max_table_records = 8;
    var markers: [6]importer.Marker = undefined;
    for (&markers, 0..) |*marker, i| marker.* = .{ .id = i, .kind = .cue, .frame = i };
    var resolver: Memory = .{ .sources = &.{ .{ .path = "stem.wav", .bytes = f.short }, .{ .path = "second.wav", .bytes = f.short } } };
    const pipeline: media.Pipeline = .{ .resolver = resolver.resolver(), .sound_options = &.{ .{ .sound = 0, .import = .{ .markers = &markers } }, .{ .sound = 1, .import = .{ .markers = &markers } } } };
    try std.testing.expectError(error.ResourceLimitExceeded, pipeline.compile(a, &ast));
    try std.testing.expectEqual(@as(usize, 0), resolver.calls);
}
test "binding aggregate lower bound rejects before scratch allocation sorting or source IO" {
    var ast = try project(9600, .resident, false, false, 1);
    defer ast.deinit();
    try addSecondSound(&ast);
    const arena = ast.arena.allocator();
    const sounds = try arena.alloc(s.Sound, 3);
    @memcpy(sounds[0..2], ast.tables.sounds);
    sounds[2] = sounds[1];
    sounds[2].key.id = 124;
    ast.tables.sounds = sounds;
    const sources = try arena.alloc(compiler.SoundSource, 3);
    @memcpy(sources[0..2], ast.sound_sources);
    sources[2] = .{ .sound = 2, .path = "third.wav" };
    ast.sound_sources = sources;
    const cues = try arena.alloc(s.Cue, 6);
    @memset(cues, .{});
    ast.tables.cues = cues;
    @constCast(ast.tables.platforms)[0].max_table_records = 8;
    var targets: [6]media.MarkerTarget = undefined;
    for (&targets, 0..) |*target, i| target.* = .{ .id = i, .target = .{ .cue = @intCast(i) } };
    const embedded = try wavWithCues(f.short, 6);
    defer a.free(embedded);
    var resolver: Memory = .{ .sources = &.{ .{ .path = "stem.wav", .bytes = embedded }, .{ .path = "second.wav", .bytes = embedded }, .{ .path = "third.wav", .bytes = embedded } } };
    const pipeline: media.Pipeline = .{ .resolver = resolver.resolver(), .sound_options = &.{
        .{ .sound = 0, .marker_targets = &targets },
        .{ .sound = 1, .marker_targets = &targets },
        .{ .sound = 2, .marker_targets = &targets },
    } };
    // Only the small sound-option index is allocated. Even failure at the first
    // or third binding scratch allocation must not mask the known budget error.
    for ([_]usize{ 1, 3, std.math.maxInt(usize) }) |fail_index| {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_index });
        try std.testing.expectError(error.ResourceLimitExceeded, pipeline.compile(failing.allocator(), &ast));
        try std.testing.expect(!failing.has_induced_failure);
        try std.testing.expectEqual(@as(usize, 1), failing.allocations);
        try std.testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        try std.testing.expectEqual(@as(usize, 0), resolver.calls);
    }
}
test "binding lower bound uses maximum with authored overlap loops and an empty later source" {
    var ast = try project(9600, .resident, false, false, 1);
    defer ast.deinit();
    try addSecondSound(&ast);
    @constCast(ast.tables.platforms)[0].max_table_records = 8;
    const cues = try ast.arena.allocator().alloc(s.Cue, 6);
    @memset(cues, .{});
    ast.tables.cues = cues;
    var markers: [6]importer.Marker = undefined;
    var targets: [6]media.MarkerTarget = undefined;
    for (&markers, &targets, 0..) |*marker, *target, i| {
        marker.* = .{ .id = i, .kind = .cue, .frame = i };
        target.* = .{ .id = i, .target = .{ .cue = @intCast(i) } };
    }
    const embedded = try wavWithCues(f.short, 6);
    defer a.free(embedded);
    var resolver: Memory = .{ .sources = &.{ .{ .path = "stem.wav", .bytes = embedded }, .{ .path = "second.wav", .bytes = f.short } } };
    // Covers authored > bindings, equality, and embedded markers > authored.
    for ([_][2]usize{ .{ 6, 2 }, .{ 6, 6 }, .{ 2, 6 } }) |counts| {
        const pipeline: media.Pipeline = .{ .resolver = resolver.resolver(), .sound_options = &.{.{ .sound = 0, .import = .{ .markers = markers[0..counts[0]], .loop = .{ .start = 0, .end = 96 } }, .marker_targets = targets[0..counts[1]] }} };
        var result = try pipeline.compile(a, &ast);
        defer result.deinit();
        try std.testing.expectEqual(@as(usize, 8), result.ir.tables.remaps.len);
        try std.testing.expectEqual(@as(u32, 8), result.ir.tables.import_reports[1].remaps.first);
        try std.testing.expectEqual(@as(u32, 0), result.ir.tables.import_reports[1].remaps.count);
        for (result.ir.tables.remaps[0..6], 0..) |remap, i| {
            try std.testing.expectEqual(@as(u64, i), remap.marker_id);
            try std.testing.expectEqual(@as(u64, i), remap.target_frame);
        }
        for (result.ir.tables.cues[0..counts[1]], 0..) |cue, i| try std.testing.expectEqual(@as(u64, i), cue.frame);
    }
}
test "actual embedded remaps are bounded by remaining aggregate capacity" {
    var ast = try project(9600, .resident, false, false, 1);
    defer ast.deinit();
    try addSecondSound(&ast);
    @constCast(ast.tables.platforms)[0].max_table_records = 8;
    const embedded = try wavWithCues(f.short, 6);
    defer a.free(embedded);
    var resolver: Memory = .{ .sources = &.{ .{ .path = "stem.wav", .bytes = embedded }, .{ .path = "second.wav", .bytes = embedded } } };
    const pipeline: media.Pipeline = .{ .resolver = resolver.resolver() };
    try std.testing.expectError(error.ResourceLimitExceeded, pipeline.compile(a, &ast));
    try std.testing.expectEqual(@as(usize, 2), resolver.calls);
}
test "loop endpoints consume aggregate remap capacity while a later empty source stays legal" {
    var ast = try project(9600, .resident, false, false, 1);
    defer ast.deinit();
    try addSecondSound(&ast);
    @constCast(ast.tables.platforms)[0].max_table_records = 8;
    var markers: [6]importer.Marker = undefined;
    for (&markers, 0..) |*marker, i| marker.* = .{ .id = i, .kind = .cue, .frame = i };
    var resolver: Memory = .{ .sources = &.{ .{ .path = "stem.wav", .bytes = f.short }, .{ .path = "second.wav", .bytes = f.short } } };
    const first: media.SoundOptions = .{ .sound = 0, .import = .{ .markers = &markers, .loop = .{ .start = 0, .end = 96 } } };
    var pipeline: media.Pipeline = .{ .resolver = resolver.resolver(), .sound_options = &.{first} };
    var result = try pipeline.compile(a, &ast);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 8), result.ir.tables.remaps.len);
    try std.testing.expectEqual(@as(u32, 8), result.ir.tables.import_reports[1].remaps.first);
    try std.testing.expectEqual(@as(u32, 0), result.ir.tables.import_reports[1].remaps.count);
    resolver.calls = 0;
    pipeline.sound_options = &.{ first, .{ .sound = 1, .import = .{ .loop = .{ .start = 0, .end = 96 } } } };
    try std.testing.expectError(error.ResourceLimitExceeded, pipeline.compile(a, &ast));
    try std.testing.expectEqual(@as(usize, 0), resolver.calls);
}
test "directory resolver rejects a FIFO without a writer and preserves no-follow leaf behavior" {
    if (@import("builtin").os.tag == .linux) {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const rc = std.os.linux.mknodat(tmp.dir.handle, "pipe", std.posix.S.IFIFO | 0o600, 0);
        try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(rc));
        var directory: media.DirectoryResolver = .{ .io = io, .dir = tmp.dir };
        const resolver = directory.resolver();
        try std.testing.expectError(error.SourceReadFailed, resolver.read(resolver.context, a, .{ .sound = 0, .path = "pipe" }, 100));
        try tmp.dir.symLink(io, "pipe", "link", .{});
        try std.testing.expectError(error.SourceReadFailed, resolver.read(resolver.context, a, .{ .sound = 0, .path = "link" }, 100));
        try tmp.dir.createDir(io, "directory", .default_dir);
        try std.testing.expectError(error.SourceReadFailed, resolver.read(resolver.context, a, .{ .sound = 0, .path = "directory" }, 100));
    } else return error.SkipZigTest;
}

test "unarranged scene library is explicit bounded streaming and retains quality gates" {
    var ast = try project(9600, .resident, false, false, 1);
    defer ast.deinit();
    // The media producer is tested alone: no segment gives this sound a storage
    // decision. The scene host separately validates its four active scenes.
    ast.tables.segments = &.{};
    ast.tables.layers = &.{};
    const frames = 384_000;
    const wav = try a.alloc(u8, 44 + frames * 2); defer a.free(wav);
    @memcpy(wav[0..44], f.mono[0..44]);
    std.mem.writeInt(u32, wav[4..8], @intCast(wav.len - 8), .little);
    std.mem.writeInt(u32, wav[40..44], frames * 2, .little);
    for (0..frames) |frame| @memcpy(wav[44 + frame * 2 ..][0..2], f.mono[44 + (frame % 2400) * 2 ..][0..2]);
    var resolver: Memory = .{ .sources = &.{.{ .path = "stem.wav", .bytes = wav }} };
    var pipeline: media.Pipeline = .{ .resolver = resolver.resolver() };
    try std.testing.expectError(error.InvalidStorageDecision, pipeline.compile(a, &ast));
    pipeline.sound_options = &.{.{ .sound = 0, .unarranged_streaming_library = true }};
    try std.testing.expectError(error.InvalidStorageDecision, pipeline.compile(a, &ast));
    pipeline.sound_options = &.{.{ .sound = 0, .unarranged_streaming_library = true, .import = .{ .loop = .{ .start = 1, .end = frames } } }};
    try std.testing.expectError(error.InvalidStorageDecision, pipeline.compile(a, &ast));
    pipeline.sound_options = &.{.{ .sound = 0, .unarranged_streaming_library = true, .import = .{ .loop = .{ .start = 0, .end = frames } } }};
    var result = try pipeline.compile(a, &ast); defer result.deinit();
    const sound = result.ir.tables.sounds[0];
    try std.testing.expectEqual(s.Storage.streaming, sound.storage);
    try std.testing.expectEqual(@as(u64, frames), sound.frames);
    try std.testing.expect(sound.chunks.count > 0 and sound.seeks.count > 0);
    try std.testing.expect(sound.import_report != s.none and sound.quality_report != s.none and sound.encoded_quality_report != s.none);
    try std.testing.expectEqual(s.Verdict.pass, result.ir.tables.quality_reports[sound.quality_report].verdict);
    try std.testing.expectEqual(s.Verdict.pass, result.ir.tables.quality_reports[sound.encoded_quality_report].verdict);
    pipeline.sound_options = &.{.{ .sound = 0, .unarranged_streaming_library = true, .import = .{ .loop = .{ .start = 0, .end = frames } }, .policy = .{ .require_lufs_range = true, .lufs_range = .{ .minimum = -5, .maximum = -1 }, .lufs_severity = .fail } }};
    try std.testing.expectError(error.AudioQualityGateFailed, pipeline.compile(a, &ast));
    resolver.sources = &.{.{ .path = "stem.wav", .bytes = "RIFF malformed retained WAV" }};
    try std.testing.expectError(error.InvalidWav, pipeline.compile(a, &ast));
    // An eight-second 44.1 kHz source maps to the same normalized 384000
    // frames and loop, but the bounded retained catalog forbids SRC inputs.
    const src_frames = 352_800;
    const src_wav = try a.alloc(u8, 44 + src_frames * 2); defer a.free(src_wav);
    @memcpy(src_wav[0..44], f.src44100[0..44]);
    std.mem.writeInt(u32, src_wav[4..8], @intCast(src_wav.len - 8), .little);
    std.mem.writeInt(u32, src_wav[40..44], src_frames * 2, .little);
    for (0..src_frames) |frame| @memcpy(src_wav[44 + frame * 2 ..][0..2], f.src44100[44 + (frame % 2205) * 2 ..][0..2]);
    resolver.sources = &.{.{ .path = "stem.wav", .bytes = src_wav }};
    pipeline.sound_options = &.{.{ .sound = 0, .unarranged_streaming_library = true, .import = .{ .loop = .{ .start = 0, .end = src_frames } } }};
    try std.testing.expectError(error.InvalidStorageDecision, pipeline.compile(a, &ast));
    resolver.sources = &.{.{ .path = "stem.wav", .bytes = f.mono }};
    pipeline.sound_options = &.{.{ .sound = 0, .unarranged_streaming_library = true, .import = .{ .loop = .{ .start = 0, .end = 2400 } } }};
    try std.testing.expectError(error.InvalidStorageDecision, pipeline.compile(a, &ast));
}

test "constant tempo retained media requires explicit selected facts and canonical exact PCM16" {
    var ast = try project(9600, .resident, false, false, 1);
    defer ast.deinit();
    ast.tables.segments = &.{};
    ast.tables.layers = &.{};
    try std.testing.expectError(error.InvalidStorageDecision,media.ConstantTempoBpm.fromBpm(127));
    const frames = 360000;
    const wav = try a.alloc(u8, 44 + frames * 2); defer a.free(wav);
    @memcpy(wav[0..44], f.mono[0..44]);
    std.mem.writeInt(u32, wav[4..8], @intCast(wav.len - 8), .little);
    std.mem.writeInt(u32, wav[40..44], frames * 2, .little);
    for (0..frames) |frame| @memcpy(wav[44 + frame * 2 ..][0..2], f.mono[44 + (frame % 2400) * 2 ..][0..2]);
    var resolver: Memory = .{ .sources = &.{.{ .path = "stem.wav", .bytes = wav }} };
    var pipeline: media.Pipeline = .{ .resolver = resolver.resolver() };
    const import: importer.Options = .{ .loop = .{ .start = 0, .end = frames } };
    pipeline.sound_options = &.{.{ .sound = 0, .unarranged_streaming_library = true, .import = import }};
    try std.testing.expectError(error.InvalidStorageDecision, pipeline.compile(a, &ast));
    for ([_]media.ConstantTempoLibrary{ .{ .bpm = .bpm128, .loop_frames = 384000 }, .{ .bpm = .bpm120, .loop_frames = 384000 } }) |selection| {
        pipeline.sound_options = &.{.{ .sound = 0, .constant_tempo_library = selection, .import = import }};
        try std.testing.expectError(error.InvalidStorageDecision, pipeline.compile(a, &ast));
    }
    pipeline.sound_options = &.{.{ .sound = 0, .constant_tempo_library = .{ .bpm = .bpm128, .loop_frames = frames }, .import = import }};
    var result = try pipeline.compile(a, &ast); defer result.deinit();
    try std.testing.expectEqual(@as(u64,frames),result.ir.tables.sounds[0].frames);
    try std.testing.expectEqual(s.Storage.streaming,result.ir.tables.sounds[0].storage);
    std.mem.writeInt(u16,wav[34..36],24,.little);
    try std.testing.expectError(error.InvalidStorageDecision,pipeline.compile(a,&ast));
    std.mem.writeInt(u16,wav[34..36],16,.little);
    pipeline.sound_options = &.{.{ .sound = 0, .constant_tempo_library = .{ .bpm = .bpm128, .loop_frames = frames }, .import = .{ .loop = .{ .start = 1, .end = frames } } }};
    try std.testing.expectError(error.InvalidStorageDecision,pipeline.compile(a,&ast));
    pipeline.sound_options = &.{.{ .sound = 0, .unarranged_streaming_library = true, .constant_tempo_library = .{ .bpm = .bpm120, .loop_frames = 384000 }, .import = import }};
    try std.testing.expectError(error.InvalidStorageDecision,pipeline.compile(a,&ast));
}

test "authored timing retained media isolates legacy options and checks actual source length" {
    var ast = try project(9600, .resident, false, false, 1);
    defer ast.deinit();
    ast.tables.segments = &.{};
    ast.tables.layers = &.{};
    var resolver: Memory = .{ .sources = &.{.{ .path = "stem.wav", .bytes = f.mono }} };
    var pipeline: media.Pipeline = .{ .resolver = resolver.resolver() };
    const import: importer.Options = .{ .loop = .{ .start = 0, .end = 2400 } };
    // Rejection occurs before codec work; these are not timing admission tokens.
    for ([_]media.SoundOptions{
        .{ .sound = 0, .authored_timing_library_frames = 0, .import = import },
        .{ .sound = 0, .authored_timing_library_frames = 384001, .import = import },
        .{ .sound = 0, .authored_timing_library_frames = 2400, .unarranged_streaming_library = true, .import = import },
        .{ .sound = 0, .authored_timing_library_frames = 2400, .fixed_meter_library = true, .import = import },
        .{ .sound = 0, .authored_timing_library_frames = 2400, .constant_tempo_library = .{ .bpm = .bpm120, .loop_frames = 384000 }, .import = import },
        .{ .sound = 0, .authored_timing_library_frames = 268800, .import = import },
        .{ .sound = 0, .authored_timing_library_frames = 2400, .import = .{ .loop = .{ .start = 1, .end = 2400 } } },
        .{ .sound = 0, .authored_timing_library_frames = 2400 },
    }) |option| {
        pipeline.sound_options = &.{option};
        try std.testing.expectError(error.InvalidStorageDecision, pipeline.compile(a, &ast));
    }
    pipeline.sound_options = &.{.{ .sound = 0, .authored_timing_library_frames = 2400, .import = import }};
    var result = try pipeline.compile(a, &ast);
    defer result.deinit();
    try std.testing.expectEqual(@as(u64, 2400), result.ir.tables.sounds[0].frames);
    try std.testing.expectEqual(s.Storage.streaming, result.ir.tables.sounds[0].storage);
    // A real alternate-rate input cannot pass by naming its normalized length.
    resolver.sources = &.{.{ .path = "stem.wav", .bytes = f.src44100 }};
    try std.testing.expectError(error.InvalidStorageDecision, pipeline.compile(a, &ast));
}

//! New explicit source-stage consumers. No compiled-bank robustness review.
const std = @import("std");
const project = @import("sme-author-project");
const pipeline = @import("sme-author-pipeline");
const ingestion = @import("sme-author-import");
const analysis = @import("sme-media-analysis");
const media = @import("sme-media-pipeline-fixtures");
const a = std.testing.allocator;
const io = std.testing.io;
const Memory = struct {
    bytes: []const u8 = media.src44100,
    reads: usize = 0,
    fn resolver(self: *Memory) pipeline.media.SourceResolver {
        return .{ .context = self, .read = read };
    }
    fn read(context: *anyopaque, allocator: std.mem.Allocator, _: pipeline.compiler.SoundSource, limit: usize) pipeline.media.Error![]u8 {
        const self: *Memory = @ptrCast(@alignCast(context));
        self.reads += 1;
        if (self.bytes.len > limit) return error.ResourceLimitExceeded;
        return allocator.dupe(u8, self.bytes);
    }
};
const selected: ingestion.AssetInput = .{ .id = "library-stem", .source = "selected.wav", .destination = "audio/original.wav" };

test "actual preliminary analysis measures source PCM without inventing a segment loop or storage" {
    var failed: ?analysis.quality.Report = null;
    var result = try analysis.analyzeOriginal(a, media.src44100, .{ .profile_hash = @splat(17) }, &failed);
    defer result.deinit();
    const view = result.view();
    try std.testing.expectEqual(.pre_arrangement, view.scope);
    try std.testing.expectEqual(.absent, view.loop_basis);
    try std.testing.expect(view.normalized_source_quality_checked);
    try std.testing.expect(!view.segment_alignment_checked and !view.segment_loop_quality_checked);
    try std.testing.expect(!view.storage_decided and !view.encoded_media_checked and !view.domain_validated and !view.bank_validated);
    try std.testing.expectEqual(@as(u32, 44100), view.source_import.source_rate_hz);
    try std.testing.expectEqual(@as(u32, 48000), view.source_import.target_rate_hz);
    try std.testing.expect(view.normalized_quality.loop == null);
    try std.testing.expect(failed == null);
    const direct = try analysis.quality.scan(a, .{ .samples = result.audio.samples, .layout = result.audio.layout, .channel_mask = result.audio.channel_mask, .source_hash = result.audio.report.source_hash, .profile_hash = @splat(17), .loop = null }, .{});
    try std.testing.expectEqualDeep(direct, result.normalized_quality);
}

test "preliminary analysis propagates real quality policy failure and owns its failed report" {
    var failed: ?analysis.quality.Report = null;
    try std.testing.expectError(error.AudioQualityGateFailed, analysis.analyzeOriginal(a, media.dc, .{ .profile_hash = @splat(1), .policy = .{ .dc_absolute_maximum = 0, .dc_severity = .fail } }, &failed));
    try std.testing.expect(failed != null);
    try std.testing.expectEqual(.fail, failed.?.verdict);
    try std.testing.expect(failed.?.failures != 0);
    try std.testing.expectError(error.MissingRequiredMeasurement, analysis.analyzeOriginal(a, media.src44100, .{ .profile_hash = @splat(1), .policy = .{ .require_loop = true } }, &failed));
    try std.testing.expect(failed == null);
}

test "new project imports captured original assets before arrangement while normal storage gate still rejects" {
    var input = try project.new(a, .{});
    defer input.deinit();
    var memory: Memory = .{};
    var failure: pipeline.Failure = .{};
    var prepared = try ingestion.preparePreArrangement(a, &input, memory.resolver(), memory.resolver(), &.{selected}, .{}, &failure);
    defer prepared.deinit();
    try std.testing.expectEqual(@as(usize, 1), memory.reads);
    try std.testing.expectEqual(@as(usize, 1), prepared.document.sourceAST().tables.sounds.len);
    try std.testing.expectEqual(@as(usize, 0), prepared.document.sourceAST().tables.segments.len);
    try std.testing.expectEqual(@as(usize, 1), prepared.analyses.len);
    try std.testing.expectEqualDeep(prepared.document.sourceAST().sound_sources[0].import.?.source_hash, prepared.analyses[0].analysis.audio.report.source_hash);
    try std.testing.expectError(error.InvalidStorageDecision, pipeline.importMedia(a, &prepared.document, memory.resolver(), .{}, &failure));
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    memory.bytes = "changed after original capture";
    var publication: ingestion.PublicationStatus = .{};
    try prepared.publish(io, tmp.dir, "library", .none, &publication);
    try std.testing.expect(publication.payload_published and publication.container_retained);
    const bytes = try tmp.dir.readFileAlloc(io, "library/audio/original.wav", a, .limited(64 * 1024));
    defer a.free(bytes);
    try std.testing.expectEqualSlices(u8, media.src44100, bytes);
}

test "source-frame marker and loop identity survive explicit pre-arrangement reimport" {
    var input = try project.new(a, .{});
    defer input.deinit();
    var memory: Memory = .{};
    var selection = selected;
    selection.import.markers = &.{.{ .id = 123, .kind = .cue, .frame = 2205 }};
    selection.import.loop = .{ .start = 0, .end = 2205, .play_count = 2 };
    var failure: pipeline.Failure = .{};
    var first = try ingestion.preparePreArrangement(a, &input, memory.resolver(), memory.resolver(), &.{selection}, .{}, &failure);
    defer first.deinit();
    var second = try ingestion.preparePreArrangement(a, &first.document, memory.resolver(), memory.resolver(), &.{selected}, .{}, &failure);
    defer second.deinit();
    try std.testing.expectEqualStrings(first.document.canonicalSource(), second.document.canonicalSource());
    const view = second.analyses[0].analysis.view();
    try std.testing.expectEqual(.source_metadata, view.loop_basis);
    try std.testing.expectEqual(@as(u64, 2205), view.marker_remaps[0].source_frame);
    try std.testing.expectEqual(@as(u64, 2400), view.marker_remaps[0].target_frame);
    try std.testing.expectEqual(@as(u64, 2205), view.source_import.source_loop.?.end);
    try std.testing.expectEqual(@as(u64, 2400), view.normalized_quality.loop.?.end);
    try std.testing.expectEqual(@as(usize, 0), second.document.sourceAST().tables.cues.len);
    try std.testing.expect(!view.storage_decided and !view.segment_loop_quality_checked);
}

test "unchanged captured source authenticates original bytes before decoding or quality" {
    var input = try project.new(a, .{});
    defer input.deinit();
    var incoming: Memory = .{};
    var failure: pipeline.Failure = .{};
    var first = try ingestion.preparePreArrangement(a, &input, incoming.resolver(), incoming.resolver(), &.{selected}, .{}, &failure);
    defer first.deinit();
    var changed: Memory = .{ .bytes = "unrelated changed original bytes" };
    var another = selected;
    another.id = "second-stem";
    another.destination = "audio/second.wav";
    try std.testing.expectError(error.SourceExpectationMismatch, ingestion.preparePreArrangement(a, &first.document, changed.resolver(), incoming.resolver(), &.{another}, .{}, &failure));
    try std.testing.expectEqual(.source_hash, failure.source_expectation.?.field);
    try std.testing.expectEqual(.media, failure.stage);
    try std.testing.expectEqual(first.analyses[0].sound_id, failure.sound_id.?);
}

test "explicit pre-arrangement preparation retains actual failed quality and aggregate limits" {
    var input = try project.new(a, .{});
    defer input.deinit();
    var memory: Memory = .{ .bytes = media.dc };
    var failure: pipeline.Failure = .{};
    try std.testing.expectError(error.AudioQualityGateFailed, ingestion.preparePreArrangement(a, &input, memory.resolver(), memory.resolver(), &.{selected}, .{ .policy = .{ .dc_absolute_maximum = 0, .dc_severity = .fail } }, &failure));
    try std.testing.expect(failure.sound_id != null and failure.quality_report != null);
    try std.testing.expectEqual(.fail, failure.quality_report.?.verdict);
    memory.bytes = media.src44100;
    try std.testing.expectError(error.ResourceLimitExceeded, ingestion.preparePreArrangement(a, &input, memory.resolver(), memory.resolver(), &.{selected}, .{ .limits = .{ .normalized_samples = 1 } }, &failure));
    try std.testing.expect(failure.quality_report == null);
}

test "real 96 kHz six-channel preliminary import keeps official normalized identity without storage" {
    const fixtures = @import("sme-import-fixtures");
    var exercised = false;
    for (fixtures.cases) |fixture| {
        if (fixture.rate != 96000 or fixture.channels != 6) continue;
        var input = try project.new(a, .{});
        defer input.deinit();
        var memory: Memory = .{ .bytes = fixture.bytes };
        var failure: pipeline.Failure = .{};
        var prepared = try ingestion.preparePreArrangement(a, &input, memory.resolver(), memory.resolver(), &.{selected}, .{}, &failure);
        defer prepared.deinit();
        const view = prepared.analyses[0].analysis.view();
        try std.testing.expectEqual(fixture.rate, view.source_import.source_rate_hz);
        try std.testing.expectEqual(fixture.channels, view.source_import.channels);
        try std.testing.expectEqual(fixture.target_frames, view.source_import.target_frames);
        try std.testing.expectEqualStrings(fixture.sha256, &std.fmt.bytesToHex(view.source_import.source_hash, .lower));
        try std.testing.expectEqualStrings(fixture.normalized_sha256, &std.fmt.bytesToHex(view.source_import.normalized_hash, .lower));
        try std.testing.expectEqual(@as(u16, 6), prepared.document.sourceAST().tables.sounds[0].channels);
        try std.testing.expectEqual(@as(usize, 0), prepared.document.sourceAST().tables.segments.len);
        try std.testing.expect(!view.storage_decided and !view.bank_validated);
        exercised = true;
    }
    try std.testing.expect(exercised);
}

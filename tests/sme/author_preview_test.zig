//! New typed preview consumers, using genuine compiled media and public owners.
const std = @import("std");
const preview = @import("sme-author-preview");
const audio = preview.audio;
const music = preview.music;
const trace = preview.trace;
const fixture = @import("sme-early-bank-fixture");
const a = std.testing.allocator;
const requests: []const preview.Request = &.{
    .{ .frame = 0, .request = .{ .request_id = 1, .payload = .{ .set_state = .{ .state = fixture.state_calm } } } },
    .{ .frame = 1024, .request = .{ .request_id = 2, .payload = .{ .set_state = .{ .state = fixture.state_active } } } },
    .{ .frame = 6144, .request = .{ .request_id = 3, .payload = .pause } },
    .{ .frame = 8192, .request = .{ .request_id = 4, .payload = .@"resume" } },
};
fn peak(samples: []const f32) f32 {
    var result: f32 = 0;
    for (samples) |sample| result = @max(result, @abs(sample));
    return result;
}
fn clear(failure: preview.Failure) !void {
    try std.testing.expect(failure.retained_session == null and !failure.cleanup_failed);
}

test "typed compatibility preview renders actual public phases and complete fresh-owner replay" {
    const bank = try fixture.build(a);
    defer a.free(bank);
    var failure: preview.Failure = .{};
    var result = try preview.render(a, bank, .{ .frame_count = 9216, .seed = 26 }, requests, &failure);
    defer result.deinit();
    try clear(failure);
    try std.testing.expect(result.replay_verified and result.capture.header.complete);
    try std.testing.expectEqual(@as(usize, 9216 * 2), result.capture.pcm.len);
    try std.testing.expectEqual(@as(usize, 4), result.capture.accepted_requests);
    try std.testing.expectEqual(@as(usize, 0), result.capture.rejected_requests);
    try std.testing.expect(peak(result.capture.pcm) > 0.1);
    try std.testing.expectEqual(@as(f32, 0), peak(result.capture.pcm[0 .. 128 * 2]));
    try std.testing.expect(peak(result.capture.pcm[128 * 2 .. 256 * 2]) > 0.01);
    try std.testing.expectEqual(@as(usize, 4), result.capture.phases.len);
    for (result.capture.phases, [_]u64{ 128, 4928, 6272, 8320 }) |phase, frame| {
        try std.testing.expectEqual(.executed, phase.outcome);
        try std.testing.expectEqual(frame, phase.effective_frame);
    }
    try std.testing.expectEqual(fixture.state_active, result.capture.final_snapshot.committed_state);
    try std.testing.expectEqual(@as(u64, 0), result.original_shutdown.sample_leases);
    try std.testing.expectEqual(@as(u64, 0), result.original_shutdown.live_instances);
    try std.testing.expectEqualDeep(result.original_shutdown, result.replay_shutdown);
    var replay = try trace.decode(trace.Input, a, result.capture.replay_bytes, 4096);
    defer replay.deinit();
    var schedule = try trace.decode(trace.ScheduleEntry, a, result.capture.schedule_bytes, 4096);
    defer schedule.deinit();
    try std.testing.expect(replay.header.complete and schedule.header.complete);
    try std.testing.expect(replay.records.len > requests.len and schedule.records.len > result.capture.phases.len);
    try std.testing.expectEqualDeep(replay.header, schedule.header);
}

test "the same real bank and requests produce deterministic PCM schedule replay and WAV" {
    const bank = try fixture.build(a);
    defer a.free(bank);
    var failure: preview.Failure = .{};
    var first = try preview.render(a, bank, .{ .frame_count = 9216, .seed = 26 }, requests, &failure);
    defer first.deinit();
    var second = try preview.render(a, bank, .{ .frame_count = 9216, .seed = 26 }, requests, &failure);
    defer second.deinit();
    try std.testing.expectEqualSlices(u8, first.capture.schedule_bytes, second.capture.schedule_bytes);
    try std.testing.expectEqualSlices(u8, first.capture.replay_bytes, second.capture.replay_bytes);
    try std.testing.expectEqualSlices(f32, first.capture.pcm, second.capture.pcm);
    try std.testing.expectEqualDeep(first.capture.pcmHash(), second.capture.pcmHash());
    const wav = try first.capture.encodeWav(a);
    defer a.free(wav);
    const again = try second.capture.encodeWav(a);
    defer a.free(again);
    try std.testing.expectEqualSlices(u8, wav, again);
    try std.testing.expectEqualStrings("RIFF", wav[0..4]);
    try std.testing.expectEqual(@as(u32, 48_000), std.mem.readInt(u32, wav[24..28], .little));
    try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, wav[22..24], .little));
    try std.testing.expectEqual(@as(usize, 44 + 9216 * 4), wav.len);
    try std.testing.expectEqualDeep(trace.replay.hashPcm(bank), first.compiled_artifact_sha256);
}

test "preview input limits and unsupported request kinds reject without runtime output" {
    const bank = try fixture.build(a);
    defer a.free(bank);
    var failure: preview.Failure = .{};
    for ([_]u32{ 0, 1, preview.max_frames + preview.quantum_frames }) |frames| try std.testing.expectError(error.InvalidArgument, preview.render(a, bank, .{ .frame_count = frames }, requests[0..1], &failure));
    try std.testing.expectError(error.InvalidArgument, preview.render(a, bank, .{ .frame_count = 256 }, &.{}, &failure));
    var request = requests[0];
    request.frame = 1;
    try std.testing.expectError(error.InvalidArgument, preview.render(a, bank, .{ .frame_count = 256 }, &.{request}, &failure));
    request = requests[0];
    request.request.payload = .{ .set_parameter = .{ .parameter = try music.MusicParameterId.fromName("author-preview-parameter"), .value = 0 } };
    try std.testing.expectError(error.UnsupportedOperation, preview.render(a, bank, .{ .frame_count = 256 }, &.{request}, &failure));
    try std.testing.expectEqual(.input, failure.stage);
    try clear(failure);
}

test "genuinely compiled unsupported bus semantics fail at the existing public owner" {
    const source = try std.mem.replaceOwned(u8, a, fixture.source, "id=\"early-mono\"\nlayout=\"mono\"", "id=\"early-mono\"\ngain_db=-3\nlayout=\"mono\"");
    defer a.free(source);
    try std.testing.expect(!std.mem.eql(u8, source, fixture.source));
    const bank = try fixture.buildSource(a, source);
    defer a.free(bank);
    var failure: preview.Failure = .{};
    try std.testing.expectError(error.UnsupportedCapability, preview.render(a, bank, .{ .frame_count = 256 }, requests[0..1], &failure));
    try std.testing.expectEqual(.create, failure.stage);
    try clear(failure);
}

test "runtime rejection preserves actual public request identity and cleans the owner" {
    const bank = try fixture.build(a);
    defer a.free(bank);
    var failure: preview.Failure = .{};
    const request: preview.Request = .{ .frame = 0, .request = .{ .request_id = 17, .payload = .pause } };
    try std.testing.expectError(error.InvalidState, preview.render(a, bank, .{ .frame_count = 256 }, &.{request}, &failure));
    try std.testing.expectEqual(@as(u64, 17), failure.rejected_request.?.id);
    try std.testing.expectEqual(error.InvalidState, failure.rejected_request.?.reason);
    try clear(failure);
}

const Memory = struct {
    fn read(_: *anyopaque, allocator: std.mem.Allocator, _: @import("sme-author-pipeline").compiler.SoundSource, limit: usize) @import("sme-author-pipeline").media.Error![]u8 {
        const bytes = @import("sme-media-pipeline-fixtures").src44100;
        if (bytes.len > limit) return error.ResourceLimitExceeded;
        return allocator.dupe(u8, bytes);
    }
};
test "source project real media build feeds the same public compatibility preview" {
    const pipeline = @import("sme-author-pipeline");
    const project = @import("sme-author-project");
    const source_fixture = @import("sme-author-pipeline-fixture");
    const source = try source_fixture.source(a, 9600, 1, "mono", 4);
    defer a.free(source);
    var input = try project.parse(a, source);
    defer input.deinit();
    var memory: u8 = 0;
    var failed_build: pipeline.Failure = .{};
    var bank = try pipeline.build(a, &input, .{ .context = &memory, .read = Memory.read }, .{}, &failed_build);
    defer bank.deinit();
    const initial = input.sourceAST().tables.states[input.sourceAST().metadata.initial_state].key.id;
    var failure: preview.Failure = .{};
    const valid_frames: u32 = 2048;
    // This fixture authors 800 ticks at 1,000,000 milli-BPM / 960 PPQ.
    // Assert the real tempo producer's result, not an extrapolated timeline.
    try std.testing.expectEqual(@as(u64, 2400), bank.owned.ir.tables.tempos[0].total_frames);
    try std.testing.expect(valid_frames % preview.quantum_frames == 0 and valid_frames <= bank.owned.ir.tables.tempos[0].total_frames);
    var result = try preview.render(a, bank.bytes.?, .{ .frame_count = valid_frames }, &.{.{ .frame = 0, .request = .{ .request_id = 1, .payload = .{ .set_state = .{ .state = @enumFromInt(initial) } } } }}, &failure);
    defer result.deinit();
    try std.testing.expect(result.replay_verified and result.capture.header.complete);
    try std.testing.expect(peak(result.capture.pcm) > 0);
    try std.testing.expectEqualDeep(bank.artifact_hash.?, result.compiled_artifact_sha256);
    try clear(failure);
}

test "source project preview beyond its finite tempo map fails and releases the actual owner" {
    const pipeline = @import("sme-author-pipeline");
    const project = @import("sme-author-project");
    const source_fixture = @import("sme-author-pipeline-fixture");
    const source = try source_fixture.source(a, 9600, 1, "mono", 4);
    defer a.free(source);
    var input = try project.parse(a, source);
    defer input.deinit();
    var memory: u8 = 0;
    var failed_build: pipeline.Failure = .{};
    var bank = try pipeline.build(a, &input, .{ .context = &memory, .read = Memory.read }, .{}, &failed_build);
    defer bank.deinit();
    const beyond_frames: u32 = 4096;
    try std.testing.expectEqual(@as(u64, 2400), bank.owned.ir.tables.tempos[0].total_frames);
    try std.testing.expect(beyond_frames % preview.quantum_frames == 0 and beyond_frames > bank.owned.ir.tables.tempos[0].total_frames);
    const initial = input.sourceAST().tables.states[input.sourceAST().metadata.initial_state].key.id;
    var failure: preview.Failure = .{};
    try std.testing.expectError(error.InvalidTempo, preview.render(a, bank.bytes.?, .{ .frame_count = beyond_frames }, &.{.{ .frame = 0, .request = .{ .request_id = 1, .payload = .{ .set_state = .{ .state = @enumFromInt(initial) } } } }}, &failure));
    try std.testing.expectEqual(preview.Stage.render, failure.stage);
    // No Product can be published on failure; an unsuccessful real close would
    // retain the session here rather than fabricate a successful cleanup.
    try clear(failure);
}

test "extracted WAV sample writer preserves exact production conversion and finite rejection" {
    var storage: [32]u8 = undefined;
    var writer = std.Io.Writer.fixed(&storage);
    try audio.device.writeWavSamples(&writer, &.{ -2, -1, -0.5, 0, 0.5, 1, 2 });
    const expected = [_]i16{ -32767, -32767, -16383, 0, 16383, 32767, 32767 };
    for (expected, 0..) |value, i| try std.testing.expectEqual(value, std.mem.readInt(i16, writer.buffered()[i * 2 ..][0..2], .little));
    var bad = std.Io.Writer.fixed(&storage);
    try std.testing.expectError(error.InvalidArgument, audio.device.writeWavSamples(&bad, &.{std.math.nan(f32)}));
    try std.testing.expectEqual(@as(usize, 0), bad.buffered().len);
}

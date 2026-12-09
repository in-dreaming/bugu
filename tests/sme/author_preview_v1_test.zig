//! New bounded consumers. No broad bank/voice review and no synthetic replay.
const std = @import("std");
const preview = @import("sme-author-preview-v1");
const compatibility = @import("sme-author-preview");
const fixture = @import("sme-early-bank-fixture");
const a = std.testing.allocator;
const start: preview.Request = .{ .frame = 0, .request = .{ .request_id = 1, .payload = .{ .set_state = .{ .state = fixture.state_calm } } } };
fn peak(pcm: []const f32) f32 {
    var value: f32 = 0;
    for (pcm) |sample| value = @max(value, @abs(sample));
    return value;
}
fn clear(failure: *preview.Failure) void {
    if (failure.retained_session != null) _ = failure.retryCleanup() catch {};
}
fn streamBank() ![]u8 {
    const capability = try std.mem.replaceOwned(u8, a, fixture.source, "\"transitions\",\"bus\"", "\"transitions\",\"bus\",\"streaming\"");
    defer a.free(capability);
    const source = try std.mem.replaceOwned(u8, a, capability, "storage=\"resident\"", "storage=\"streaming\"");
    defer a.free(source);
    return fixture.buildSource(a, source);
}

test "V1 preview uses public tickets and actual PCM then destroys all owners" {
    const bytes = try fixture.build(a);
    defer a.free(bytes);
    var failure: preview.Failure = .{};
    defer clear(&failure);
    var result = try preview.render(a, bytes, .{ .frame_count = 2048 }, &.{start}, &failure);
    defer result.deinit();
    try std.testing.expect(!result.complete_recording and !result.replay_verified);
    try std.testing.expect(failure.retained_session == null);
    try std.testing.expect(peak(result.capture.pcm) > 0.01);
    try std.testing.expectEqual(@as(usize, 1), result.capture.submissions.len);
    try std.testing.expectEqual(@as(usize, 2), result.capture.receipts.len);
    try std.testing.expectEqualDeep(result.capture.submissions[0].ticket, result.capture.receipts[0].ticket);
    try std.testing.expect(result.capture.receipts[0].event == .accepted);
    try std.testing.expect(result.capture.receipts[1].event == .terminal);
    try std.testing.expect(result.capture.receipts[1].event.terminal == .executed);
    try std.testing.expectEqual(@as(u64, 2048), result.capture.final_snapshot.render_frame);
    try std.testing.expectEqual(@as(u64, 0), result.shutdown.sample_leases);
    try std.testing.expectEqual(@as(u64, 0), result.shutdown.live_instances);
    try std.testing.expectEqual(@as(usize, 0), result.shutdown.provider.live);
}

test "streaming V1 capture uses real encoded provider and repeats rendering without a replay claim" {
    const bytes = try streamBank();
    defer a.free(bytes);
    const requests: []const preview.Request = &.{ start, .{ .frame = 1024, .request = .{ .request_id = 2, .payload = .pause } }, .{ .frame = 2048, .request = .{ .request_id = 3, .payload = .@"resume" } } };
    var failure: preview.Failure = .{};
    defer clear(&failure);
    var first = try preview.render(a, bytes, .{ .frame_count = 4096 }, requests, &failure);
    defer first.deinit();
    var second = try preview.render(a, bytes, .{ .frame_count = 4096 }, requests, &failure);
    defer second.deinit();
    try std.testing.expect(!first.complete_recording and !first.replay_verified);
    try std.testing.expect(peak(first.capture.pcm) > 0.001);
    try std.testing.expect(first.shutdown.provider.opened > 0 and first.shutdown.provider.read_attempts > 0);
    try std.testing.expectEqual(first.shutdown.provider.opened, first.shutdown.provider.closed);
    try std.testing.expectEqual(@as(usize, 0), first.shutdown.provider.live);
    try std.testing.expectEqualSlices(f32, first.capture.pcm, second.capture.pcm);
    try std.testing.expectEqualDeep(first.capture.receipts, second.capture.receipts);
    const wav = try first.capture.encodeWav(a);
    defer a.free(wav);
    try std.testing.expectEqualStrings("RIFF", wav[0..4]);
    try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, wav[22..24], .little));
}

test "provider close failure retains the final-teardown session and exact encoded bytes for retry" {
    const bytes = try streamBank();
    defer a.free(bytes);
    var failure: preview.Failure = .{};
    defer clear(&failure);
    try std.testing.expectError(error.SourceCloseFailed, preview.render(a, bytes, .{ .frame_count = 2048, .source_fault = .{ .fail_close_call = 1 } }, &.{start}, &failure));
    try std.testing.expectEqual(error.SourceCloseFailed, failure.first_error.?);
    try std.testing.expectEqual(preview.ClosePhase.final_teardown, failure.cleanup_phase.?);
    const retained = failure.retained_session.?;
    try std.testing.expect(retained.provider.counts.live > 0);
    try std.testing.expect(retained.provider.loaded.tables.blob.len > 0);
    const before_ticks = retained.control_tick_calls;
    const before_render = retained.renderer.callObservation().sequence;
    const report = try failure.retryCleanup();
    try std.testing.expectEqual(before_ticks, report.control_tick_calls);
    try std.testing.expectEqual(before_render, report.render_call_sequence);
    try std.testing.expectEqual(report.provider.opened, report.provider.closed);
    try std.testing.expectEqual(@as(usize, 0), report.provider.live);
    try std.testing.expect(failure.retained_session == null);
    // Successful retry does not erase the original operation failure.
    try std.testing.expectEqual(error.SourceCloseFailed, failure.first_error.?);
}

test "partial provider open failure preserves its load reason while actual rollback closes prior tokens" {
    const bytes = try streamBank();
    defer a.free(bytes);
    var failure: preview.Failure = .{};
    defer clear(&failure);
    try std.testing.expectError(error.LoadFailed, preview.render(a, bytes, .{ .frame_count = 2048, .source_fault = .{ .fail_open_call = 2 } }, &.{start}, &failure));
    try std.testing.expectEqual(preview.music.MusicRuntimeFailureV1.source_unavailable, failure.load_failure.?);
    try std.testing.expectEqual(preview.Stage.load, failure.stage);
    try std.testing.expect(failure.retained_session == null);
}

test "V1 input and actual unsupported-bank admission fail without claiming a render" {
    const bytes = try fixture.build(a);
    defer a.free(bytes);
    var failure: preview.Failure = .{};
    defer clear(&failure);
    try std.testing.expectError(error.InvalidArgument, preview.render(a, bytes, .{ .frame_count = 1 }, &.{start}, &failure));
    var request = start;
    request.request.payload = .{ .set_parameter = .{ .parameter = try preview.music.MusicParameterId.fromName("unsupported"), .value = 0 } };
    try std.testing.expectError(error.InvalidArgument, preview.render(a, bytes, .{ .frame_count = 256 }, &.{request}, &failure));
    const source = try std.mem.replaceOwned(u8, a, fixture.source, "id=\"early-mono\"\nlayout=\"mono\"", "id=\"early-mono\"\ngain_db=-3\nlayout=\"mono\"");
    defer a.free(source);
    const unsupported = try fixture.buildSource(a, source);
    defer a.free(unsupported);
    try std.testing.expectError(error.LoadFailed, preview.render(a, unsupported, .{ .frame_count = 256 }, &.{start}, &failure));
    try std.testing.expectEqual(preview.music.MusicRuntimeFailureV1.unsupported_capability, failure.load_failure.?);
    try std.testing.expect(failure.retained_session == null);
}

test "composed source retains genuine compatibility fresh-owner replay" {
    const bytes = try fixture.build(a);
    defer a.free(bytes);
    var failure: compatibility.Failure = .{};
    var result = try compatibility.render(a, bytes, .{ .frame_count = 2048 }, &.{.{ .frame = start.frame, .request = start.request }}, &failure);
    defer result.deinit();
    try std.testing.expect(result.replay_verified and result.capture.header.complete);
    try std.testing.expect(failure.retained_session == null);
}


test "partial source opens plus persistent close failure retain first cause and retryable rollback" {
    const bytes = try streamBank();
    defer a.free(bytes);
    var failure: preview.Failure = .{};
    defer clear(&failure);
    try std.testing.expectError(error.SourceCloseFailed, preview.render(a, bytes, .{ .frame_count = 2048, .source_fault = .{ .fail_open_call = 2, .fail_close = true } }, &.{start}, &failure));
    try std.testing.expectEqual(error.SourceUnavailable, failure.first_provider_error.?);
    try std.testing.expectEqual(error.SourceUnavailable, failure.first_error.?);
    try std.testing.expectEqual(error.SourceCloseFailed, failure.cleanup_error.?);
    const retained = failure.retained_session.?;
    try std.testing.expectEqual(@as(usize, 1), retained.provider.counts.opened);
    try std.testing.expectEqual(@as(usize, 1), retained.provider.counts.live);
    retained.provider.fault.fail_close = false;
    const report = try failure.retryCleanup();
    try std.testing.expectEqual(@as(usize, 1), report.provider.closed);
    try std.testing.expectEqual(@as(usize, 0), report.provider.live);
    try std.testing.expectEqual(error.SourceUnavailable, failure.first_error.?);
}

test "V1 capture preserves caller request identity separately from owner allocated tickets" {
    const bytes = try fixture.build(a);
    defer a.free(bytes);
    var first = start;
    first.request.request_id = 40;
    var failure: preview.Failure = .{};
    defer clear(&failure);
    var result = try preview.render(a, bytes, .{ .frame_count = 2048 }, &.{ first, .{ .frame = 1024, .request = .{ .request_id = 90, .payload = .pause } } }, &failure);
    defer result.deinit();
    try std.testing.expectEqual(@as(u64, 40), result.capture.submissions[0].input_request_id);
    try std.testing.expectEqual(@as(u64, 1), result.capture.submissions[0].ticket.request_id);
    try std.testing.expectEqual(@as(u64, 90), result.capture.submissions[1].input_request_id);
    try std.testing.expectEqual(@as(u64, 2), result.capture.submissions[1].ticket.request_id);
}


test "a real failing Control tick still exposes the original request and rejection receipt" {
    const bytes = try streamBank();
    defer a.free(bytes);
    var first = start;
    first.request.request_id = 40;
    var failure: preview.Failure = .{};
    defer clear(&failure);
    try std.testing.expectError(error.SourceReadFailed, preview.render(a, bytes, .{ .frame_count = 2048, .fail_first_capture_read = true }, &.{first}, &failure));
    try std.testing.expectEqual(error.SourceReadFailed, failure.first_error.?);
    try std.testing.expectEqual(preview.Stage.capture, failure.stage);
    try std.testing.expectEqual(@as(u64, 40), failure.rejected_request_id.?);
    try std.testing.expectEqual(@as(u64, 1), failure.rejected_ticket_id.?);
    try std.testing.expectEqual(preview.music.MusicRuntimeFailureV1.source_io, failure.rejected_reason.?);
    try std.testing.expect(failure.retained_session == null);
}

test "bank-backed provider authenticates identities and preserves live tokens on failed close" {
    const bytes = try streamBank();
    defer a.free(bytes);
    const provider = try preview.source.Provider.create(a, bytes, .{ .fail_close_call = 1 });
    defer provider.destroy() catch {};
    const sound = provider.loaded.tables.sounds[provider.sounds[0]];
    var request: preview.music.MusicSourceProviderV1.Request = .{ .bank_hash = provider.loaded.content_hash, .asset_generation = provider.loaded.metadata.generation, .sound_id = sound.key.id, .encoded_hash = sound.audio_hash, .encoded_bytes = sound.blob_length };
    const callback = provider.provider();
    request.asset_generation += 1;
    try std.testing.expectError(error.InvalidSource, callback.open(callback.context, request));
    request.asset_generation -= 1;
    const opened = try callback.open(callback.context, request);
    var prefix: [4]u8 = undefined;
    try callback.read_at(callback.context, opened.token, 0, &prefix);
    try std.testing.expectEqualStrings("OggS", &prefix);
    try std.testing.expectError(error.InvalidSource, callback.read_at(callback.context, opened.token, sound.blob_length - 1, &prefix));
    try std.testing.expectError(error.SourceCloseFailed, callback.close(callback.context, opened.token));
    try std.testing.expectEqual(@as(usize, 1), provider.counts.live);
    try std.testing.expectError(error.DrainPending, provider.destroy());
    try callback.read_at(callback.context, opened.token, 0, &prefix);
    try callback.close(callback.context, opened.token);
    try std.testing.expectError(error.InvalidSource, callback.open(callback.context, request));
    try std.testing.expectError(error.InvalidSource, callback.close(callback.context, opened.token));
    try std.testing.expectError(error.InvalidSource, callback.read_at(callback.context, opened.token, 0, &prefix));
    try std.testing.expectEqual(@as(usize, 0), provider.counts.live);
}

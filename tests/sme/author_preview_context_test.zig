//! Authored four-type conditions through the finite public V1 preview route.
//! Contexts are real Control requests; pulse expectations do not use runtime DSP.
const std = @import("std");
const preview = @import("sme-author-preview-v1");
const f = @import("sme-runtime-context-fixture");
const music = preview.music;
const t = std.testing;
const a = t.allocator;
const first: preview.Request = .{ .frame = 0, .request = .{ .request_id = 40, .payload = .{ .set_state = .{ .state = f.state_source } } } };
const target: preview.Request = .{ .frame = 2048, .request = .{ .request_id = 90, .payload = .{ .set_state = .{ .state = f.state_target } } } };
const frames: u32 = 6144;
fn context(frame: u32, id: u64, index: usize) preview.Request {
    return .{ .frame = frame, .request = .{ .request_id = id, .payload = f.payload(index, true) } };
}
fn clear(failure: *preview.Failure) void {
    if (failure.retained_session != null) _ = failure.retryCleanup() catch @panic("Preview context cleanup failed");
}
fn clean(failure: preview.Failure) !void {
    try t.expect(failure.retained_session == null);
    try t.expect(failure.cleanup_error == null and failure.cleanup_phase == null);
}
fn shutdown(result: *const preview.Product, count: u32) !void {
    try t.expect(!result.complete_recording and !result.replay_verified);
    try t.expectEqual(@as(u64, count), result.capture.final_snapshot.render_frame);
    try t.expect(!result.capture.final_snapshot.pending);
    try t.expectEqual(@as(u64, 0), result.shutdown.sample_leases);
    try t.expectEqual(@as(u64, 0), result.shutdown.live_instances);
    try t.expectEqual(@as(usize, 0), result.shutdown.provider.live);
    try t.expectEqual(result.shutdown.provider.opened, result.shutdown.provider.closed);
}
fn executed(result: *const preview.Product, submission_index: usize) !u64 {
    const ticket = result.capture.submissions[submission_index].ticket;
    var found: ?u64 = null;
    for (result.capture.receipts) |receipt| {
        if (!std.meta.eql(ticket, receipt.ticket) or receipt.event != .terminal) continue;
        try t.expect(found == null);
        try t.expect(receipt.event.terminal == .executed);
        try t.expectEqual(.executed, receipt.event.terminal.executed.outcome);
        found = receipt.event.terminal.executed.effective_frame;
    }
    return found orelse error.MissingExecutedReceipt;
}
fn applied(result: *const preview.Product, submission_index: usize, submitted_frame: u32, applied_frame: u64, caller_id: u64) !void {
    const submission = result.capture.submissions[submission_index];
    try t.expectEqual(caller_id, submission.input_request_id);
    try t.expectEqual(submitted_frame, submission.frame);
    try t.expectEqual(@as(u64, submission_index + 1), submission.ticket.request_id);
    var accepted_count: usize = 0;
    var terminal_count: usize = 0;
    for (result.capture.receipts) |receipt| {
        if (!std.meta.eql(submission.ticket, receipt.ticket)) continue;
        try t.expectEqual(@as(u16, 1), receipt.version);
        switch (receipt.event) {
            .accepted => |position| {
                accepted_count += 1;
                try t.expectEqual(applied_frame, position.render_frame);
                try t.expectEqual(applied_frame / preview.quantum_frames + 1, position.control_tick);
            },
            .terminal => |terminal| {
                terminal_count += 1;
                // A context must never be reported as an executed Render phase.
                try t.expect(terminal == .control_applied);
                try t.expectEqual(applied_frame, terminal.control_applied.render_frame);
                try t.expectEqual(applied_frame / preview.quantum_frames + 1, terminal.control_applied.control_tick);
                // No Worker facts are pending at these resident stable frontiers.
                try t.expectEqual(@as(u64, 0), terminal.control_applied.input_order);
            },
        }
    }
    try t.expectEqual(@as(usize, 1), accepted_count);
    try t.expectEqual(@as(usize, 1), terminal_count);
}
fn pulse(index: usize, cursor: u64) f32 {
    const shape = f.base.pulses[index];
    const phase = cursor % shape.period;
    const value: i16 = if (phase < shape.onset or phase >= shape.onset + 2 * f.base.pulse_half_width) 0 else if (phase < shape.onset + f.base.pulse_half_width) shape.amplitude else -shape.amplitude;
    const mono: f32 = @as(f32, @floatFromInt(value)) / 32768;
    return mono * @as(f32, 0.70710678118654752440);
}
fn expectPcm(result: *const preview.Product, high: bool, has_transition: bool) !void {
    const start = try executed(result, 0);
    const gate = if (has_transition) try executed(result, result.capture.submissions.len - 1) else result.capture.options.frame_count;
    try t.expect(start < 768 and gate > 2048);
    if (has_transition) try t.expect(gate + 400 < result.capture.options.frame_count);
    var positive_source: usize = 0;
    var positive_target: usize = 0;
    for (0..result.capture.options.frame_count) |frame| {
        var expected: f32 = 0;
        if (frame >= start and frame < gate) {
            expected = pulse(0, frame - start) + pulse(1, frame - start);
            if (expected > 0) positive_source += 1;
        } else if (frame >= gate) {
            expected = if (high) pulse(4, frame - gate) else pulse(2, frame - gate) + pulse(3, frame - gate);
            if (expected > 0) positive_target += 1;
        }
        for (0..2) |channel| try t.expectApproxEqAbs(expected, result.capture.pcm[frame * 2 + channel], 0.000001);
    }
    try t.expect(positive_source > 20);
    if (has_transition) try t.expect(positive_target > 20);
    try t.expectEqual(if (!has_transition) f.segment_source else if (high) f.segment_high else f.segment_low, result.capture.final_snapshot.committed_segment);
}

test "preview contexts apply all four types before later state selection and match independent high versus baseline pulses" {
    const bytes = try f.build();
    defer a.free(bytes);
    var failure: preview.Failure = .{};
    defer clear(&failure);
    var baseline = try preview.render(a, bytes, .{ .frame_count = frames }, &.{ first, target }, &failure);
    defer baseline.deinit();
    try clean(failure);
    try expectPcm(&baseline, false, true);
    try shutdown(&baseline, frames);
    const requests = [_]preview.Request{ first, context(768, 50, 0), context(1024, 60, 1), context(1280, 70, 2), context(1536, 80, 3), target };
    var changed = try preview.render(a, bytes, .{ .frame_count = frames }, &requests, &failure);
    defer changed.deinit();
    try clean(failure);
    try t.expectEqual(@as(usize, 6), changed.capture.submissions.len);
    try t.expectEqual(@as(usize, 12), changed.capture.receipts.len);
    for ([_]u32{ 768, 1024, 1280, 1536 }, 0..) |frame, i| try applied(&changed, i + 1, frame, frame, 50 + @as(u64, i) * 10);
    try expectPcm(&changed, true, true);
    try shutdown(&changed, frames);
    const gate = try executed(&changed, 5);
    try t.expectEqual(gate, try executed(&baseline, 1));
    // Setting context does not audibly reselect the currently entered source.
    try t.expectEqualSlices(f32, baseline.capture.pcm[0..@intCast(gate * 2)], changed.capture.pcm[0..@intCast(gate * 2)]);
    try t.expect(!std.mem.eql(f32, baseline.capture.pcm, changed.capture.pcm));
}

test "applied preview contexts alone leave the initial source selected and unchanged" {
    const bytes = try f.build();
    defer a.free(bytes);
    var failure: preview.Failure = .{};
    defer clear(&failure);
    var baseline = try preview.render(a, bytes, .{ .frame_count = 3072 }, &.{first}, &failure);
    defer baseline.deinit();
    var changed = try preview.render(a, bytes, .{ .frame_count = 3072 }, &.{ first, context(768, 50, 0), context(1024, 60, 1), context(1280, 70, 2), context(1536, 80, 3) }, &failure);
    defer changed.deinit();
    try clean(failure);
    try t.expectEqualSlices(f32, baseline.capture.pcm, changed.capture.pcm);
    try expectPcm(&changed, true, false);
    try t.expectEqual(@as(usize, 10), changed.capture.receipts.len);
    for ([_]u32{ 768, 1024, 1280, 1536 }, 0..) |frame, i| try applied(&changed, i + 1, frame, frame, 50 + @as(u64, i) * 10);
    try shutdown(&baseline, 3072);
    try shutdown(&changed, 3072);
}

test "finite capture accepts actual final-tick context completion but rejects a third unfinished same-frontier context" {
    const bytes = try f.build();
    defer a.free(bytes);
    var failure: preview.Failure = .{};
    defer clear(&failure);
    // One queued request is accepted per integrated tick. The existing final
    // frontier tick can complete the second; completing the third needs time
    // outside this capture and must never turn cleanup into successful evidence.
    var complete = try preview.render(a, bytes, .{ .frame_count = 1024 }, &.{ first, context(768, 50, 0), context(768, 60, 1) }, &failure);
    defer complete.deinit();
    try applied(&complete, 1, 768, 768, 50);
    try applied(&complete, 2, 768, 1024, 60);
    try t.expectEqual(@as(usize, 6), complete.capture.receipts.len);
    try shutdown(&complete, 1024);
    try t.expectError(error.IncompleteContextRequest, preview.render(a, bytes, .{ .frame_count = 1024 }, &.{ first, context(768, 50, 0), context(768, 60, 1), context(768, 70, 2) }, &failure));
    try t.expectEqual(error.IncompleteContextRequest, failure.first_error.?);
    try t.expectEqual(preview.Stage.capture, failure.stage);
    try t.expect(failure.rejected_reason == null);
    try clean(failure);
}

fn inputFailure(expected: anyerror, request: preview.Request, config: ?music.MusicRuntimeConfigV1) !void {
    var failure: preview.Failure = .{};
    defer clear(&failure);
    try t.expectError(expected, preview.render(a, &.{}, .{ .frame_count = 2048, .runtime_config = config }, &.{ first, request }, &failure));
    try t.expectEqual(preview.Stage.input, failure.stage);
    try t.expectEqual(expected, failure.first_error.?);
    try t.expect(failure.load_failure == null);
    try clean(failure);
}

test "preview frame-zero and crossfade contexts refuse before load and invalid public values remain invalid" {
    try inputFailure(error.InvalidArgument, context(0, 50, 0), null);
    const Bind = std.meta.Child(@FieldType(@FieldType(music.MusicRuntimeConfigV1, "crossfade"), "bindings"));
    const bindings = [_]Bind{.{ .transition_id = try music.hashName("early-to-active"), .curve = .linear }};
    try inputFailure(error.UnsupportedOperation, context(768, 50, 0), .{ .context = 1, .seed = 1, .kind = .offline, .control_driver = .integrated, .quantum_frames = preview.quantum_frames, .streaming_reservation = .release_profile, .crossfade = .{ .bindings = &bindings } });
    for ([_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32) }) |value| {
        var request = context(768, 50, 2);
        request.request.payload.set_context.value = .{ .scalar = value };
        try inputFailure(error.InvalidState, request, null);
    }
    var zero_key = context(768, 50, 0);
    zero_key.request.payload.set_context.key = @enumFromInt(0);
    try inputFailure(error.InvalidState, zero_key, null);
    var zero_id = context(768, 50, 3);
    zero_id.request.payload.set_context.value = .{ .id = @enumFromInt(0) };
    try inputFailure(error.InvalidState, zero_id, null);
}

test "preview keeps genuine unknown type scalar-range and Busy rejection reasons with complete cleanup" {
    const bytes = try f.build();
    defer a.free(bytes);
    const invalid = [_]music.MusicRequestPayload{
        .{ .set_context = .{ .key = try music.MusicContextId.fromName("absent-context"), .value = .{ .boolean = true } } },
        .{ .set_context = .{ .key = f.keys[0], .value = .{ .integer = 1 } } },
        .{ .set_context = .{ .key = f.keys[2], .value = .{ .scalar = 32768 } } },
    };
    for (invalid, 0..) |payload, i| {
        var failure: preview.Failure = .{};
        defer clear(&failure);
        const expected = if (i == 2) error.InvalidScalar else error.InvalidMusicGraph;
        try t.expectError(expected, preview.render(a, bytes, .{ .frame_count = 2048 }, &.{ first, .{ .frame = 768, .request = .{ .request_id = 50, .payload = payload } } }, &failure));
        try t.expectEqual(expected, failure.first_error.?);
        try t.expectEqual(preview.Stage.capture, failure.stage);
        try t.expectEqual(@as(u64, 50), failure.rejected_request_id.?);
        try t.expectEqual(@as(u64, 2), failure.rejected_ticket_id.?);
        try t.expectEqual(music.MusicRuntimeFailureV1.invalid_bank, failure.rejected_reason.?);
        try clean(failure);
    }
    var failure: preview.Failure = .{};
    defer clear(&failure);
    try t.expectError(error.RequestRejected, preview.render(a, bytes, .{ .frame_count = frames }, &.{ first, target, context(2304, 100, 0) }, &failure));
    try t.expectEqual(error.RequestRejected, failure.first_error.?);
    try t.expectEqual(preview.Stage.capture, failure.stage);
    try t.expectEqual(@as(u64, 100), failure.rejected_request_id.?);
    try t.expectEqual(@as(u64, 3), failure.rejected_ticket_id.?);
    try t.expectEqual(music.MusicRuntimeFailureV1.request_in_progress, failure.rejected_reason.?);
    try clean(failure);
}

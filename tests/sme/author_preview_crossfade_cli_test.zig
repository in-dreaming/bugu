//! Author-project -> real media/compiler -> CLI -> WAV and request receipts.
//! Float PCM uses independent full Opus decodes plus scalar analytic curves.
//! The provider consumes real encoded bank bytes; this is not a disk-streaming,
//! device, complete recorder or fresh-owner replay qualification.
const std = @import("std");
const cli = @import("sme-authoring-cli");
const preview = @import("sme-author-preview-v1");
const fixture = @import("author_preview_crossfade_fixture.zig");
const f = fixture.runtime;
const t = std.testing;
const a = t.allocator;
const io = t.io;
const Binding = preview.configuration.CrossfadeBinding;
const requests = [_]preview.Request{
    .{ .frame = 0, .request = .{ .request_id = 1, .payload = .{ .set_state = .{ .state = f.state_source } } } },
    .{ .frame = 1024, .request = .{ .request_id = 2, .payload = .{ .set_state = .{ .state = f.state_target } } } },
};
fn config(bindings: []const Binding) preview.music.MusicRuntimeConfigV1 {
    return .{ .context = 1, .seed = 1, .kind = .offline, .control_driver = .integrated, .quantum_frames = 256, .streaming_reservation = .release_profile, .crossfade = .{ .bindings = bindings } };
}
fn invoke(dir: std.Io.Dir, argv: []const []const u8, options: cli.Options) cli.diagnostics.Result {
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(a);
    defer err.deinit();
    return cli.run(a, io, dir, argv, &out.writer, &err.writer, options);
}
fn run(dir: std.Io.Dir, curve: []const u8, options: cli.Options) cli.diagnostics.Result {
    return invoke(dir, &.{ "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "8192", "--state-at", "1024", fixture.target_name, "--crossfade-binding", fixture.transition_name, curve }, options);
}
fn expectResult(result: cli.diagnostics.Result, code: u8) !void {
    if (result.exit_code != code) std.debug.print("crossfade CLI exit={d} diagnostic={s} stage={s} first={?s}\n", .{ result.exit_code, if (result.primary) |p| p.code else "none", @tagName(result.preview_v1_failure.stage), if (result.preview_v1_failure.first_error) |err| @errorName(err) else null });
    try t.expectEqual(code, result.exit_code);
    try t.expect(result.preview_failure.retained_session == null and result.preview_v1_failure.retained_session == null);
    try t.expect(result.preview_v1_failure.cleanup_error == null);
}
fn absent(dir: std.Io.Dir) !void {
    try t.expectError(error.FileNotFound, dir.statFile(io, "fresh", .{ .follow_symlinks = false }));
}
fn read(dir: std.Io.Dir, path: []const u8) ![]u8 {
    return dir.readFileAlloc(io, path, a, .limited(2 * 1024 * 1024));
}
fn clear(failure: *preview.Failure) void {
    if (failure.retained_session) |session| {
        session.provider.fault.fail_close = false;
        _ = failure.retryCleanup() catch {};
    }
}
fn coreTimeline(capture: *const preview.Capture, curve: fixture.Curve) !f.Timeline {
    try t.expectEqual(@as(usize, 2), capture.submissions.len);
    try t.expectEqual(@as(usize, 4), capture.receipts.len);
    var frames: [2]u64 = undefined;
    for (capture.submissions, 0..) |submission, index| {
        try t.expectEqual(@as(u64, index + 1), submission.input_request_id);
        try t.expectEqual(requests[index].frame, submission.frame);
        var accepted: usize = 0;
        var terminals: usize = 0;
        for (capture.receipts) |receipt| {
            if (!std.meta.eql(receipt.ticket, submission.ticket)) continue;
            switch (receipt.event) {
                .accepted => accepted += 1,
                .terminal => |terminal| {
                    terminals += 1;
                    try t.expect(terminal == .executed);
                    frames[index] = terminal.executed.effective_frame;
                },
            }
        }
        try t.expectEqual(@as(usize, 1), accepted);
        try t.expectEqual(@as(usize, 1), terminals);
    }
    try t.expectEqual(frames[0] + f.exit_frame, frames[1]);
    return .{ .curve = curve, .source_start = frames[0], .target_start = frames[1] };
}
fn observedTimeline(bytes: []const u8, curve: fixture.Curve) !f.Timeline {
    var parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try t.expect(!root.get("complete_recording").?.bool);
    const submissions = root.get("submitted_tickets").?.array.items;
    const receipts = root.get("capture_receipts").?.array.items;
    try t.expectEqual(@as(usize, 2), submissions.len);
    try t.expectEqual(@as(usize, 4), receipts.len);
    var frames: [2]u64 = undefined;
    for (submissions, 0..) |submission, index| {
        const ticket = submission.object.get("request_id").?.integer;
        try t.expectEqual(@as(i64, @intCast(index + 1)), submission.object.get("input_request_id").?.integer);
        try t.expectEqual(@as(i64, requests[index].frame), submission.object.get("input_frame").?.integer);
        var accepted: usize = 0;
        var terminals: usize = 0;
        for (receipts) |receipt| {
            const row = receipt.object;
            if (row.get("request_id").?.integer != ticket) continue;
            if (std.mem.eql(u8, row.get("event").?.string, "accepted")) {
                accepted += 1;
            } else {
                terminals += 1;
                try t.expectEqualStrings("executed", row.get("terminal").?.string);
                frames[index] = @intCast(row.get("phase").?.object.get("effective_frame").?.integer);
            }
        }
        try t.expectEqual(@as(usize, 1), accepted);
        try t.expectEqual(@as(usize, 1), terminals);
    }
    const snapshot = root.get("final_snapshot").?.object;
    try t.expectEqual(@as(i64, fixture.frame_count), snapshot.get("render_frame").?.integer);
    // Stable IDs occupy the full u64 domain; a dynamic JSON integer is i64.
    const StateView = struct { final_snapshot: struct { committed_state: u64 } };
    var state = try std.json.parseFromSlice(StateView, a, bytes, .{ .ignore_unknown_fields = true });
    defer state.deinit();
    try t.expectEqual(f.state_target.value(), state.value.final_snapshot.committed_state);
    try t.expect(!snapshot.get("pending").?.bool);
    try t.expectEqual(frames[0] + f.exit_frame, frames[1]);
    return .{ .curve = curve, .source_start = frames[0], .target_start = frames[1] };
}
fn expectManifest(bytes: []const u8) !void {
    var parsed = try std.json.parseFromSlice(std.json.Value, a, bytes, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try t.expectEqualStrings("v1_integrated_stereo_render_only", root.get("runtime_mode").?.string);
    try t.expect(!root.get("complete_recording").?.bool and !root.get("fresh_owner_replay_verified").?.bool);
    try t.expectEqual(@as(i64, 2), root.get("submitted_requests").?.integer);
    try t.expectEqual(@as(i64, fixture.frame_count), root.get("frame_count").?.integer);
    try t.expectEqual(@as(usize, 4), root.get("files").?.array.items.len);
    const shutdown = root.get("shutdown").?.object;
    try t.expectEqual(@as(i64, 0), shutdown.get("sample_leases").?.integer);
    try t.expectEqual(@as(i64, 0), shutdown.get("live_instances").?.integer);
    const provider = shutdown.get("provider").?.object;
    try t.expectEqual(@as(i64, 4), provider.get("opened").?.integer);
    try t.expect(provider.get("read_attempts").?.integer > 0);
    try t.expectEqual(provider.get("opened").?.integer, provider.get("closed").?.integer);
    try t.expectEqual(@as(i64, 0), provider.get("live").?.integer);
}
/// PCM16 truncation is tested separately from the 2e-5 float-PCM criterion.
/// Quantize the analytic result independently; at most one integer LSB covers
/// the bounded float difference. No production WAV writer supplies this oracle.
fn expectWav(bytes: []const u8, oracle: *const f.Oracle, timeline: f.Timeline) !void {
    try t.expectEqual(@as(usize, 44 + fixture.frame_count * 4), bytes.len);
    try t.expectEqualStrings("RIFF", bytes[0..4]);
    try t.expectEqualStrings("WAVEfmt ", bytes[8..16]);
    try t.expectEqual(@as(u16, 1), std.mem.readInt(u16, bytes[20..22], .little));
    try t.expectEqual(@as(u16, 2), std.mem.readInt(u16, bytes[22..24], .little));
    try t.expectEqual(@as(u32, 48_000), std.mem.readInt(u32, bytes[24..28], .little));
    try t.expectEqual(@as(u16, 16), std.mem.readInt(u16, bytes[34..36], .little));
    try t.expectEqualStrings("data", bytes[36..40]);
    for (0..fixture.frame_count) |frame| {
        const expected = try oracle.expected(timeline, frame);
        try t.expect(@abs(expected) < 1);
        const quantized: i32 = @intFromFloat(expected * 32767);
        for (0..2) |channel| {
            const offset = 44 + frame * 4 + channel * 2;
            const actual: i32 = std.mem.readInt(i16, bytes[offset..][0..2], .little);
            try t.expect(@abs(actual - quantized) <= 1);
        }
    }
}

test "crossfade CLI renders both explicit curves from original project media with independent PCM and receipts" {
    var linear = t.tmpDir(.{});
    defer linear.cleanup();
    var equal_power = t.tmpDir(.{});
    defer equal_power.cleanup();
    var wavs: [2][]u8 = undefined;
    var completed: usize = 0;
    defer for (wavs[0..completed]) |bytes| a.free(bytes);
    var first_bank: ?[]u8 = null;
    defer if (first_bank) |bytes| a.free(bytes);
    var timelines: [2]f.Timeline = undefined;
    for ([_]std.Io.Dir{ linear.dir, equal_power.dir }, [_]fixture.Curve{ .linear, .equal_power }, [_][]const u8{ "linear", "equal-power" }, 0..) |dir, curve, name, index| {
        try fixture.setup(a, io, dir, .{});
        var built = try fixture.build(a, io, dir);
        defer built.deinit();
        var oracle = try f.Oracle.decode(built.bytes.?);
        defer oracle.deinit();
        const binding = [_]Binding{.{ .transition_id = f.transition_id, .curve = curve }};
        var failure: preview.Failure = .{};
        defer clear(&failure);
        var rendered = try preview.render(a, built.bytes.?, .{ .frame_count = fixture.frame_count, .runtime_config = config(&binding) }, &requests, &failure);
        defer rendered.deinit();
        const timeline = try coreTimeline(&rendered.capture, curve);
        const evidence = try oracle.expectPcm(timeline, 0, rendered.capture.pcm);
        try t.expectEqual(@as(usize, 640), evidence.overlap_frames);
        try t.expectEqual(@as(usize, 1), evidence.first_overlap);
        try t.expectEqual(@as(usize, 1), evidence.last_overlap);
        try t.expectEqual(@as(usize, 1), evidence.first_full_target);
        try t.expect(evidence.nonzero_expected > 0 and evidence.source_frames > 0 and evidence.target_frames > 0);
        try t.expectEqual(@as(u64, 0), rendered.shutdown.sample_leases);
        try t.expectEqual(@as(u64, 0), rendered.shutdown.live_instances);
        try t.expectEqual(@as(usize, 0), rendered.shutdown.provider.live);
        try t.expectEqual(rendered.shutdown.provider.opened, rendered.shutdown.provider.closed);
        const result = run(dir, name, .{});
        try expectResult(result, 0);
        try t.expectEqualStrings("author.PreviewV1Rendered", result.primary.?.code);
        try t.expect(result.preview_publication.payload_published);
        const bank = try read(dir, "fresh/bank.smebank");
        defer a.free(bank);
        try t.expectEqualSlices(u8, built.bytes.?, bank);
        if (first_bank) |bytes| try t.expectEqualSlices(u8, bytes, bank) else first_bank = try a.dupe(u8, bank);
        const observations = try read(dir, "fresh/observations.json");
        defer a.free(observations);
        timelines[index] = try observedTimeline(observations, curve);
        try t.expectEqualDeep(timeline, timelines[index]);
        const manifest = try read(dir, "fresh/manifest.json");
        defer a.free(manifest);
        try expectManifest(manifest);
        wavs[index] = try read(dir, "fresh/preview.wav");
        completed += 1;
        try expectWav(wavs[index], &oracle, timelines[index]);
        // The failed second publication preserves every committed output byte.
        const repeated = run(dir, if (curve == .linear) "equal-power" else "linear", .{});
        try expectResult(repeated, 4);
        try t.expectEqualStrings("io.OutputExists", repeated.primary.?.code);
        for ([_][]const u8{ "fresh/bank.smebank", "fresh/observations.json", "fresh/manifest.json", "fresh/preview.wav" }, [_][]const u8{ bank, observations, manifest, wavs[index] }) |path, expected| {
            const unchanged = try read(dir, path);
            defer a.free(unchanged);
            try t.expectEqualSlices(u8, expected, unchanged);
        }
    }
    try t.expectEqual(timelines[0].source_start, timelines[1].source_start);
    try t.expectEqual(timelines[0].target_start, timelines[1].target_start);
    const begin: usize = @intCast(44 + timelines[0].target_start.? * 4);
    const end = begin + 640 * 4;
    try t.expectEqualSlices(u8, wavs[0][0..begin], wavs[1][0..begin]);
    try t.expect(!std.mem.eql(u8, wavs[0][begin..end], wavs[1][begin..end]));
    try t.expectEqualSlices(u8, wavs[0][end..], wavs[1][end..]);
}

test "crossfade CLI rejects unknown and duplicate IDs and unsupported modes without publication" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try fixture.setup(a, io, tmp.dir, .{});
    const unknown = invoke(tmp.dir, &.{ "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "8192", "--crossfade-binding", "missing-transition", "linear" }, .{});
    try expectResult(unknown, 2);
    try t.expectEqual(@as(?usize, 10), unknown.primary.?.args.usage.argument_index);
    try t.expect(unknown.preview_v1_failure.first_error == null);
    try absent(tmp.dir);
    for ([_][]const []const u8{
        &.{ "preview", "missing", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "8192", "--crossfade-binding", fixture.transition_name, "linear", "--crossfade-binding", fixture.transition_name, "equal-power" },
        &.{ "preview", "missing", "--into", "fresh", "--frames", "8192", "--crossfade-binding", fixture.transition_name, "linear" },
        &.{ "preview", "missing", "--runtime", "v1", "--into", "fresh", "--frames", "8192", "--crossfade-binding", fixture.transition_name, "linear" },
    }) |argv| {
        const result = invoke(tmp.dir, argv, .{});
        try expectResult(result, 2);
        try t.expect(result.preview_v1_failure.first_error == null);
        try absent(tmp.dir);
    }
}

test "crossfade CLI preserves real no-fade and unbound-fade admission failures" {
    var no_fade = t.tmpDir(.{});
    defer no_fade.cleanup();
    try fixture.setup(a, io, no_fade.dir, .{ .fade_ticks = 0, .tail_frames = 0, .overlap_frames = 0 });
    const invalid = run(no_fade.dir, "linear", .{});
    try expectResult(invalid, 3);
    try t.expectEqualStrings("preview.V1LoadFailed", invalid.primary.?.code);
    try t.expectEqual(preview.music.MusicRuntimeFailureV1.source_io, invalid.preview_v1_failure.load_failure.?);
    try absent(no_fade.dir);
    var unbound = t.tmpDir(.{});
    defer unbound.cleanup();
    try fixture.setup(a, io, unbound.dir, .{});
    const result = invoke(unbound.dir, &.{ "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "8192", "--state-at", "1024", fixture.target_name }, .{});
    try expectResult(result, 5);
    try t.expectEqual(preview.music.MusicRuntimeFailureV1.unsupported_capability, result.preview_v1_failure.load_failure.?);
    try absent(unbound.dir);
}

test "crossfade CLI pause and corrupt source failures cannot publish a success bundle" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try fixture.setup(a, io, tmp.dir, .{});
    const paused = invoke(tmp.dir, &.{ "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "8192", "--crossfade-binding", fixture.transition_name, "linear", "--pause-at", "1024" }, .{});
    try expectResult(paused, 5);
    try t.expectEqualStrings("preview.V1UnsupportedOperation", paused.primary.?.code);
    try absent(tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "audio/calm-a.wav", .data = "broken original media" });
    const corrupt = run(tmp.dir, "equal-power", .{});
    try t.expect(corrupt.exit_code != 0);
    try t.expectEqual(@as(usize, 0), corrupt.output_count);
    try t.expect(corrupt.preview_v1_failure.retained_session == null);
    try absent(tmp.dir);
}

test "crossfade preview keeps owned config through source failure and retryable close failure" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try fixture.setup(a, io, tmp.dir, .{});
    var built = try fixture.build(a, io, tmp.dir);
    defer built.deinit();
    const binding = [_]Binding{.{ .transition_id = f.transition_id, .curve = .equal_power }};
    var failure: preview.Failure = .{};
    defer clear(&failure);
    try t.expectError(error.SourceReadFailed, preview.render(a, built.bytes.?, .{ .frame_count = fixture.frame_count, .runtime_config = config(&binding), .fail_first_capture_read = true }, &requests, &failure));
    try t.expectEqual(error.SourceReadFailed, failure.first_error.?);
    try t.expect(failure.retained_session == null);
    failure = .{};
    try t.expectError(error.SourceCloseFailed, preview.render(a, built.bytes.?, .{ .frame_count = fixture.frame_count, .runtime_config = config(&binding), .source_fault = .{ .fail_close_call = 1 } }, &requests, &failure));
    try t.expectEqual(error.SourceCloseFailed, failure.first_error.?);
    try t.expectEqual(preview.ClosePhase.final_teardown, failure.cleanup_phase.?);
    const retained = failure.retained_session.?;
    try t.expectEqualDeep(binding[0], retained.owned_config.value.crossfade.bindings[0]);
    try t.expect(retained.owned_config.value.crossfade.bindings.ptr != binding[0..].ptr);
    const ticks = retained.control_tick_calls;
    const renders = retained.renderer.callObservation().sequence;
    const report = try failure.retryCleanup();
    try t.expectEqual(ticks, report.control_tick_calls);
    try t.expectEqual(renders, report.render_call_sequence);
    try t.expectEqual(@as(u64, 0), report.sample_leases);
    try t.expectEqual(@as(u64, 0), report.live_instances);
    try t.expectEqual(report.provider.opened, report.provider.closed);
    try t.expectEqual(@as(usize, 0), report.provider.live);
    try t.expect(failure.retained_session == null and failure.cleanup_error == null);
    try t.expectEqual(error.SourceCloseFailed, failure.first_error.?);
}

test "crossfade CLI failed publication removes staging and retains no owner" {
    for ([_]cli.preview_bundle.Fault{ .file_write, .publish }) |fault| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        try fixture.setup(a, io, tmp.dir, .{});
        const result = run(tmp.dir, "linear", .{ .preview_fault = fault });
        try expectResult(result, 4);
        try t.expect(!result.preview_publication.payload_published);
        try t.expectEqual(@as(usize, 0), result.output_count);
        try absent(tmp.dir);
    }
}

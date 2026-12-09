//! Actual on-disk authored context declarations, original WAVs and public CLI.
//! Published PCM is checked against authored pulses, not an accepted-state stub.
const std = @import("std");
const cli = @import("sme-authoring-cli");
const f = @import("sme-runtime-context-fixture");
const t = std.testing;
const a = t.allocator;
const io = t.io;
const names = [_][]const u8{ "context-bool", "context-integer", "context-scalar", "context-id" };
const values = [_][]const u8{ "true", "-9223372036854775791", "0.5", "18446744073709551614" };
fn invoke(dir: std.Io.Dir, argv: []const []const u8) cli.diagnostics.Result {
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(a);
    defer err.deinit();
    return cli.run(a, io, dir, argv, &out.writer, &err.writer, .{});
}
fn clear(result: *cli.diagnostics.Result) void {
    if (result.preview_v1_failure.retained_session != null) _ = result.retryPreviewV1Cleanup() catch @panic("CLI preview context cleanup failed");
}
fn expectResult(result: cli.diagnostics.Result, exit: u8) !void {
    if (result.exit_code != exit) std.debug.print("context CLI exit={d} diagnostic={s} first={?s}\n", .{ result.exit_code, if (result.primary) |p| p.code else "none", if (result.preview_v1_failure.first_error) |e| @errorName(e) else null });
    try t.expectEqual(exit, result.exit_code);
    try t.expect(result.preview_failure.retained_session == null and result.preview_v1_failure.retained_session == null);
    try t.expect(result.preview_v1_failure.cleanup_error == null and result.preview_v1_failure.cleanup_phase == null);
}
fn absent(dir: std.Io.Dir) !void {
    try t.expectError(error.FileNotFound, dir.statFile(io, "fresh", .{ .follow_symlinks = false }));
}
fn usage(result: cli.diagnostics.Result, reason: cli.arguments.Reason, index: usize) !void {
    try expectResult(result, 2);
    try t.expect(result.primary.?.args == .usage);
    try t.expectEqual(reason, result.primary.?.args.usage.reason);
    try t.expectEqual(index, result.primary.?.args.usage.argument_index.?);
    try t.expectEqual(@as(usize, 0), result.output_count);
    try t.expect(!result.preview_publication.payload_published);
}
fn json(dir: std.Io.Dir, path: []const u8) !std.json.Parsed(std.json.Value) {
    const bytes = try dir.readFileAlloc(io, path, a, .limited(256 * 1024));
    defer a.free(bytes);
    return std.json.parseFromSlice(std.json.Value, a, bytes, .{ .allocate = .alloc_always });
}
fn unsigned(value: std.json.Value) !u64 {
    return switch (value) {
        .integer => |number| @intCast(number),
        .number_string => |number| std.fmt.parseInt(u64, number, 10),
        else => error.ExpectedUnsignedJsonInteger,
    };
}
fn pulse(index: usize, cursor: u64) f32 {
    const shape = f.base.pulses[index];
    const phase = cursor % shape.period;
    const value: i16 = if (phase < shape.onset or phase >= shape.onset + 2 * f.base.pulse_half_width) 0 else if (phase < shape.onset + f.base.pulse_half_width) shape.amplitude else -shape.amplitude;
    return (@as(f32, @floatFromInt(value)) / 32768) * @as(f32, 0.70710678118654752440);
}
const Captured = struct { wav: []u8, gate: u64 };
fn verifyBundle(dir: std.Io.Dir, folder: []const u8, high: bool) !Captured {
    const observation_path = try std.fmt.allocPrint(a, "{s}/observations.json", .{folder});
    defer a.free(observation_path);
    var observations = try json(dir, observation_path);
    defer observations.deinit();
    const root = observations.value.object;
    const expected_submissions: usize = if (high) 6 else 2;
    try t.expectEqual(expected_submissions, root.get("submitted_tickets").?.array.items.len);
    const receipts = root.get("capture_receipts").?.array.items;
    try t.expectEqual(expected_submissions * 2, receipts.len);
    var start: ?u64 = null;
    var gate: ?u64 = null;
    var context_terminals: usize = 0;
    var context_accepted: usize = 0;
    for (receipts) |item| {
        const receipt = item.object;
        const id = try unsigned(receipt.get("request_id").?);
        const is_context = high and id >= 2 and id <= 5;
        if (std.mem.eql(u8, receipt.get("event").?.string, "accepted")) {
            if (is_context) {
                context_accepted += 1;
                const position = receipt.get("accepted").?.object;
                const frame = 768 + (id - 2) * 256;
                try t.expectEqual(frame, try unsigned(position.get("render_frame").?));
                try t.expectEqual(frame / 256 + 1, try unsigned(position.get("control_tick").?));
            }
            continue;
        }
        if (is_context) {
            context_terminals += 1;
            try t.expectEqualStrings("control_applied", receipt.get("terminal").?.string);
            try t.expect(receipt.get("phase") == null);
            const position = receipt.get("control_applied").?.object;
            const frame = 768 + (id - 2) * 256;
            try t.expectEqual(frame, try unsigned(position.get("render_frame").?));
            try t.expectEqual(frame / 256 + 1, try unsigned(position.get("control_tick").?));
            try t.expectEqual(@as(u64, 0), try unsigned(position.get("input_order").?));
        } else {
            try t.expectEqualStrings("executed", receipt.get("terminal").?.string);
            const effective = try unsigned(receipt.get("phase").?.object.get("effective_frame").?);
            if (id == 1) {
                try t.expect(start == null);
                start = effective;
            } else {
                try t.expect(gate == null);
                gate = effective;
            }
        }
    }
    try t.expectEqual(@as(usize, if (high) 4 else 0), context_terminals);
    try t.expectEqual(context_terminals, context_accepted);
    try t.expect(start.? < 768 and gate.? > 2048 and gate.? + 400 < 6144);
    const snapshot = root.get("final_snapshot").?.object;
    try t.expectEqual((if (high) f.segment_high else f.segment_low).value(), try unsigned(snapshot.get("committed_segment").?));
    try t.expectEqual(@as(u64, 6144), try unsigned(snapshot.get("render_frame").?));
    try t.expect(!snapshot.get("pending").?.bool);
    const wav_path = try std.fmt.allocPrint(a, "{s}/preview.wav", .{folder});
    defer a.free(wav_path);
    const wav = try dir.readFileAlloc(io, wav_path, a, .limited(128 * 1024));
    errdefer a.free(wav);
    try t.expectEqualStrings("RIFF", wav[0..4]);
    try t.expectEqualStrings("data", wav[36..40]);
    try t.expectEqual(@as(usize, 44 + 6144 * 4), wav.len);
    for (0..6144) |frame| {
        const sample: f32 = if (frame < start.?) 0 else if (frame < gate.?) pulse(0, frame - start.?) + pulse(1, frame - start.?) else if (high) pulse(4, frame - gate.?) else pulse(2, frame - gate.?) + pulse(3, frame - gate.?);
        // Independent pulse -> documented signed PCM16 WAV conversion.
        const expected: i16 = @intFromFloat(sample * 32767);
        for (0..2) |channel| try t.expectEqual(expected, std.mem.readInt(i16, wav[44 + (frame * 2 + channel) * 2 ..][0..2], .little));
    }
    const manifest_path = try std.fmt.allocPrint(a, "{s}/manifest.json", .{folder});
    defer a.free(manifest_path);
    var manifest = try json(dir, manifest_path);
    defer manifest.deinit();
    const summary = manifest.value.object;
    try t.expect(!summary.get("complete_recording").?.bool and !summary.get("fresh_owner_replay_verified").?.bool);
    const shutdown = summary.get("shutdown").?.object;
    try t.expectEqual(@as(u64, 0), try unsigned(shutdown.get("sample_leases").?));
    try t.expectEqual(@as(u64, 0), try unsigned(shutdown.get("live_instances").?));
    const provider = shutdown.get("provider").?.object;
    try t.expectEqual(@as(u64, 0), try unsigned(provider.get("live").?));
    try t.expectEqual(try unsigned(provider.get("opened").?), try unsigned(provider.get("closed").?));
    return .{ .wav = wav, .gate = gate.? };
}

test "CLI four exact typed contexts select high pulse PCM while unchanged authored defaults select baseline low" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try f.setup(io, tmp.dir);
    var baseline = invoke(tmp.dir, &.{ "preview", ".", "--runtime", "v1", "--render-only", "--into", "low", "--frames", "6144", "--state-at", "2048", "early-active" });
    defer clear(&baseline);
    try expectResult(baseline, 0);
    const low = try verifyBundle(tmp.dir, "low", false);
    defer a.free(low.wav);
    // 9 base + 4*4 context + 3 state = 28, below the existing 32-token limit.
    const args = [_][]const u8{ "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "6144", "--context-at", "768", names[0], values[0], "--context-at", "1024", names[1], values[1], "--context-at", "1280", names[2], values[2], "--context-at", "1536", names[3], values[3], "--state-at", "2048", "early-active" };
    try t.expectEqual(@as(usize, 28), args.len);
    var result = invoke(tmp.dir, &args);
    defer clear(&result);
    try expectResult(result, 0);
    try t.expectEqualStrings("author.PreviewV1Rendered", result.primary.?.code);
    try t.expect(result.preview_publication.payload_published);
    const high = try verifyBundle(tmp.dir, "fresh", true);
    defer a.free(high.wav);
    try t.expectEqual(low.gate, high.gate);
    try t.expectEqualSlices(u8, low.wav[0..@intCast(44 + low.gate * 4)], high.wav[0..@intCast(44 + high.gate * 4)]);
    try t.expect(!std.mem.eql(u8, low.wav, high.wav));
}

test "CLI declared types accept boolean signed-i64 and nonzero-u64 endpoints and finite Q16-range f32" {
    const valid = [_]struct { key: []const u8, value: []const u8 }{
        .{ .key = names[0], .value = "false" },
        .{ .key = names[1], .value = "-9223372036854775808" },
        .{ .key = names[1], .value = "+9223372036854775807" },
        .{ .key = names[2], .value = "-32768" },
        .{ .key = names[2], .value = "32767.998046875" },
        .{ .key = names[3], .value = "1" },
        .{ .key = names[3], .value = "18446744073709551615" },
    };
    for (valid) |item| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        try f.setup(io, tmp.dir);
        const args = [_][]const u8{ "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2048", "--context-at", "768", item.key, item.value };
        var result = invoke(tmp.dir, &args);
        defer clear(&result);
        try expectResult(result, 0);
        var observations = try json(tmp.dir, "fresh/observations.json");
        defer observations.deinit();
        const receipts = observations.value.object.get("capture_receipts").?.array.items;
        try t.expectEqual(@as(usize, 4), receipts.len);
        try t.expectEqualStrings("control_applied", receipts[3].object.get("terminal").?.string);
        const snapshot = observations.value.object.get("final_snapshot").?.object;
        try t.expectEqual(f.segment_source.value(), try unsigned(snapshot.get("committed_segment").?));
    }
}

test "CLI unknown keys malformed typed values zero IDs nonfinite scalars and integer Q16 overflow publish nothing" {
    const bad = [_]struct { key: []const u8, value: []const u8 }{
        .{ .key = "absent-context", .value = "true" },
        .{ .key = names[0], .value = "TRUE" },
        .{ .key = names[0], .value = "1" },
        .{ .key = names[1], .value = "1.5" },
        .{ .key = names[1], .value = "1e3" },
        .{ .key = names[1], .value = "0x10" },
        .{ .key = names[1], .value = "9223372036854775808" },
        .{ .key = names[1], .value = "-9223372036854775809" },
        .{ .key = names[2], .value = "garbage" },
        .{ .key = names[2], .value = "nan" },
        .{ .key = names[2], .value = "inf" },
        .{ .key = names[2], .value = "-inf" },
        .{ .key = names[2], .value = "32768" },
        .{ .key = names[2], .value = "-32769" },
        .{ .key = names[3], .value = "0" },
        .{ .key = names[3], .value = "-1" },
        .{ .key = names[3], .value = "18446744073709551616" },
        .{ .key = names[3], .value = "1.5" },
    };
    for (bad, 0..) |item, index| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        try f.setup(io, tmp.dir);
        const args = [_][]const u8{ "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2048", "--context-at", "768", item.key, item.value };
        var result = invoke(tmp.dir, &args);
        defer clear(&result);
        try usage(result, if (index == 0) .invalid_id else .invalid_value, if (index == 0) 11 else 12);
        try absent(tmp.dir);
    }
}

test "CLI diagnostic option ownership keeps report path and exact context frame key value indices" {
    for (0..3) |slot| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        try f.setup(io, tmp.dir);
        var args = [_][]const u8{ "--diagnostics-json", "report.json", "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2048", "--context-at", "768", names[0], "true" };
        args[12 + slot] = "--diagnostics-json";
        var result = invoke(tmp.dir, &args);
        defer clear(&result);
        try usage(result, if (slot == 1) .invalid_id else .invalid_value, 12 + slot);
        try absent(tmp.dir);
        var report = try json(tmp.dir, "report.json");
        defer report.deinit();
        try t.expect(!report.value.object.get("success").?.bool);
        const details = report.value.object.get("diagnostics").?.array.items[0].object.get("args").?.object;
        try t.expectEqual(@as(u64, 12 + slot), try unsigned(details.get("argument_index").?));
        try t.expectEqualStrings(if (slot == 1) "invalid_id" else "invalid_value", details.get("reason").?.string);
    }
}

test "CLI refuses context frame zero compatibility replay and crossfade modes before project IO" {
    const bad = [_][]const []const u8{
        &.{ "preview", "missing", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2048", "--context-at", "0", names[0], "true" },
        &.{ "preview", "missing", "--into", "fresh", "--frames", "2048", "--context-at", "768", names[0], "true" },
        &.{ "preview", "missing", "--runtime", "v1", "--into", "fresh", "--frames", "2048", "--context-at", "768", names[0], "true" },
        &.{ "preview", "missing", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2048", "--context-at", "768", names[0], "true", "--crossfade-binding", "early-to-active", "linear" },
    };
    for (bad) |args| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var result = invoke(tmp.dir, args);
        defer clear(&result);
        try expectResult(result, 2);
        try t.expect(result.primary.?.args == .usage);
        try t.expectEqual(@as(usize, 0), result.output_count);
        try absent(tmp.dir);
    }
}

test "CLI real Busy and unfinished final-window context failures never publish preview directories" {
    for ([_]bool{ false, true }) |incomplete| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        try f.setup(io, tmp.dir);
        const args: []const []const u8 = if (incomplete)
            &.{ "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "1024", "--context-at", "768", names[0], values[0], "--context-at", "768", names[1], values[1], "--context-at", "768", names[2], values[2] }
        else
            &.{ "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "6144", "--state-at", "2048", "early-active", "--context-at", "2304", names[0], values[0] };
        var result = invoke(tmp.dir, args);
        defer clear(&result);
        try expectResult(result, 3);
        try t.expectEqualStrings(if (incomplete) "preview.V1IncompleteContextRequest" else "preview.V1RequestRejected", result.primary.?.code);
        try t.expectEqual(if (incomplete) error.IncompleteContextRequest else error.RequestRejected, result.preview_v1_failure.first_error.?);
        if (incomplete) {
            try t.expect(result.preview_v1_failure.rejected_reason == null);
        } else {
            try t.expectEqual(f.music.MusicRuntimeFailureV1.request_in_progress, result.preview_v1_failure.rejected_reason.?);
            try t.expectEqual(@as(u64, 3), result.preview_v1_failure.rejected_request_id.?);
            try t.expectEqual(@as(u64, 3), result.preview_v1_failure.rejected_ticket_id.?);
        }
        try t.expectEqual(@as(usize, 0), result.output_count);
        try t.expect(!result.preview_publication.payload_published);
        try absent(tmp.dir);
    }
}

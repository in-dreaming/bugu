//! Bounded argv grammar only. Authored context types and values belong to dispatch.
const std = @import("std");
const arguments = @import("sme-authoring-cli").arguments;
const t = std.testing;
const basic = [_][]const u8{ "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2048" };

fn parseOptions(options: []const []const u8) arguments.Invocation {
    var argv: [arguments.max_tokens][]const u8 = undefined;
    std.debug.assert(basic.len + options.len <= argv.len);
    @memcpy(argv[0..basic.len], &basic);
    @memcpy(argv[basic.len..][0..options.len], options);
    return arguments.parse(argv[0 .. basic.len + options.len]);
}

fn expectFailure(inv: arguments.Invocation, kind: arguments.FailureKind, reason: arguments.Reason, index: ?usize) !void {
    try t.expect(inv.failure != null);
    try t.expectEqual(kind, inv.failure.?.kind);
    try t.expectEqual(reason, inv.failure.?.reason);
    try t.expectEqual(index, inv.failure.?.argument_index);
}

test "context requests borrow names and exact u64 and i64 boundary text" {
    var name = [_]u8{ 'm', 'o', 'd', 'e' };
    var maximum = "18446744073709551615".*;
    var minimum = "-9223372036854775808".*;
    const parsed = parseOptions(&.{ "--context-at", "256", &name, &maximum, "--context-at", "256", &name, &minimum });
    try t.expect(parsed.failure == null);
    try t.expectEqual(@as(usize, 2), parsed.preview_request_count);
    const requests = parsed.preview_requests[0..parsed.preview_request_count];
    for (requests, 0..) |request, index| {
        try t.expectEqual(.context, request.kind);
        try t.expectEqual(@as(u32, 256), request.frame);
        try t.expectEqual(@as(usize, 9) + index * 4, request.argument_index);
        try t.expect(request.context.ptr == name[0..].ptr);
        try t.expectEqualStrings("mode", request.context);
        try t.expectEqualStrings("", request.state);
        try t.expectEqualStrings("", request.parameter);
        try t.expectEqual(@as(f32, 0), request.value);
    }
    try t.expect(requests[0].context_value.ptr == maximum[0..].ptr);
    try t.expect(requests[1].context_value.ptr == minimum[0..].ptr);
    try t.expectEqualStrings("18446744073709551615", requests[0].context_value);
    try t.expectEqualStrings("-9223372036854775808", requests[1].context_value);
    name[0] = 'M';
    maximum[maximum.len - 1] = '4';
    minimum[minimum.len - 1] = '7';
    try t.expectEqualStrings("Mode", requests[0].context);
    try t.expectEqualStrings("18446744073709551614", requests[0].context_value);
    try t.expectEqualStrings("-9223372036854775807", requests[1].context_value);
}

test "context parsing leaves typed value validation and source names to dispatch" {
    for ([_][]const u8{ "true", "false", "True", "0", "-1", "+1", "0.25", "1e-2", "nan", "inf", "1e999", "18446744073709551616", "-9223372036854775809", "no-number", "1.2.3", "--diagnostics-json" }) |value| {
        const parsed = parseOptions(&.{ "--context-at", "256", "not/a:source id", value });
        try t.expect(parsed.failure == null);
        try t.expectEqualStrings("not/a:source id", parsed.preview_requests[0].context);
        try t.expectEqualStrings(value, parsed.preview_requests[0].context_value);
        try t.expectEqual(@as(f32, 0), parsed.preview_requests[0].value);
    }
    const option_name = parseOptions(&.{ "--context-at", "256", "--runtime", "--context-at" });
    try t.expect(option_name.failure == null);
    try t.expectEqualStrings("--runtime", option_name.preview_requests[0].context);
    try t.expectEqualStrings("--context-at", option_name.preview_requests[0].context_value);
}

test "context owns three required values and rejects empty names and values" {
    for ([_][]const []const u8{
        &.{"--context-at"},
        &.{ "--context-at", "256" },
        &.{ "--context-at", "256", "mode" },
    }) |options| try expectFailure(parseOptions(options), .invalid_arguments, .missing, 9);
    try expectFailure(parseOptions(&.{ "--context-at", "256", "", "true" }), .invalid_arguments, .empty, 11);
    try expectFailure(parseOptions(&.{ "--context-at", "256", "mode", "" }), .invalid_arguments, .empty, 12);
    try expectFailure(parseOptions(&.{ "--context-at", "256", "mode", "true", "extra" }), .invalid_arguments, .extra, 13);
}

test "context frames must be positive bounded aligned and inside the capture" {
    for ([_][]const u8{ "", "0", "000", "1", "255", "257", "-256", "+256", "256.0", "256e0", "524544", "4294967296" }) |frame| {
        try expectFailure(parseOptions(&.{ "--context-at", frame, "mode", "true" }), .invalid_arguments, .invalid_value, 10);
    }
    for ([_][]const u8{ "2048", "2304", "524288" }) |frame| {
        try expectFailure(parseOptions(&.{ "--context-at", frame, "mode", "true" }), .invalid_arguments, .invalid_value, 10);
    }
    const last = arguments.parse(&.{ "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "524288", "--context-at", "524032", "mode", "true" });
    try t.expect(last.failure == null);
    try t.expectEqual(@as(u32, 524032), last.preview_requests[0].frame);
    // The positive restriction is context-only; existing frame-zero inputs stay valid.
    const zero = parseOptions(&.{ "--state-at", "0", "idle", "--parameter-at", "0", "intensity", "0.25" });
    try t.expect(zero.failure == null);
}

test "context shares stable argv order with every existing request kind" {
    const parsed = parseOptions(&.{ "--state-at", "0", "idle", "--parameter-at", "0", "intensity", "0.25", "--context-at", "256", "mode", "true", "--pause-at", "256", "--context-at", "256", "mode", "false", "--resume-at", "512", "--stop-at", "768" });
    try t.expect(parsed.failure == null);
    try t.expectEqual(@as(usize, 7), parsed.preview_request_count);
    const requests = parsed.preview_requests[0..parsed.preview_request_count];
    const kinds = [_]@FieldType(arguments.PreviewRequest, "kind"){ .state, .parameter, .context, .pause, .context, .@"resume", .stop };
    const frames = [_]u32{ 0, 0, 256, 256, 256, 512, 768 };
    const indices = [_]usize{ 9, 12, 16, 20, 22, 26, 28 };
    for (requests, kinds, frames, indices) |request, kind, frame, index| {
        try t.expectEqual(kind, request.kind);
        try t.expectEqual(frame, request.frame);
        try t.expectEqual(index, request.argument_index);
        if (kind != .context) {
            try t.expectEqualStrings("", request.context);
            try t.expectEqualStrings("", request.context_value);
        }
    }
    try t.expectEqualStrings("idle", requests[0].state);
    try t.expectEqualStrings("intensity", requests[1].parameter);
    try t.expectEqual(@as(f32, 0.25), requests[1].value);
    try t.expectEqualStrings("true", requests[2].context_value);
    try t.expectEqualStrings("false", requests[4].context_value);
    try expectFailure(parseOptions(&.{ "--state-at", "512", "idle", "--context-at", "256", "mode", "true" }), .invalid_arguments, .invalid_value, 13);
    try expectFailure(parseOptions(&.{ "--context-at", "512", "mode", "true", "--pause-at", "256" }), .invalid_arguments, .invalid_value, 14);
    try expectFailure(parseOptions(&.{ "--context-at", "512", "mode", "true", "--context-at", "256", "mode", "false" }), .invalid_arguments, .invalid_value, 14);
    const interleaved = parseOptions(&.{ "--context-at", "256", "mode", "true", "--layer-gain-binding", "music", "intensity", "--state-at", "256", "active" });
    try t.expect(interleaved.failure == null);
    try t.expectEqual(@as(usize, 2), interleaved.preview_request_count);
    try t.expectEqual(@as(usize, 1), interleaved.preview_layer_gain_binding_count);
    const sampled = parseOptions(&.{ "--parameter-sampling", "observed-control-v1", "--layer-gain-binding", "music", "intensity", "--context-at", "256", "mode", "true", "--parameter-at", "256", "intensity", "0.5" });
    try t.expect(sampled.failure == null);
    try t.expectEqual(.observed_control_v1, sampled.preview_parameter_sampling);
    try t.expectEqual(@as(usize, 2), sampled.preview_request_count);
}

test "context requires explicit V1 render only regardless of option position" {
    for ([_][]const []const u8{
        &.{ "preview", "." },
        &.{ "preview", ".", "--into", "fresh", "--frames", "2048" },
        &.{ "preview", ".", "--render-only", "--into", "fresh", "--frames", "2048" },
        &.{ "preview", ".", "--runtime", "compatibility", "--into", "fresh", "--frames", "2048" },
        &.{ "preview", ".", "--runtime", "compatibility", "--render-only", "--into", "fresh", "--frames", "2048" },
        &.{ "preview", ".", "--runtime", "v1", "--into", "fresh", "--frames", "2048" },
    }) |prefix| {
        var argv: [arguments.max_tokens][]const u8 = undefined;
        @memcpy(argv[0..prefix.len], prefix);
        @memcpy(argv[prefix.len..][0..4], &[_][]const u8{ "--context-at", "256", "mode", "true" });
        try expectFailure(arguments.parse(argv[0 .. prefix.len + 4]), .invalid_arguments, .unsupported_target, null);
    }
    const first = arguments.parse(&.{ "preview", ".", "--context-at", "256", "mode", "true", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2048" });
    try t.expect(first.failure == null);
    try t.expectEqual(@as(usize, 2), first.preview_requests[0].argument_index);
    for ([_][]const []const u8{
        &.{ "preview", ".", "--runtime", "v1", "--render-only", "--context-at", "256", "mode", "true" },
        &.{ "preview", ".", "--runtime", "v1", "--render-only", "--context-at", "256", "mode", "true", "--into", "fresh" },
        &.{ "preview", ".", "--runtime", "v1", "--render-only", "--context-at", "256", "mode", "true", "--frames", "2048" },
    }) |argv| try expectFailure(arguments.parse(argv), .invalid_arguments, .missing, null);
}

test "context rejects explicit crossfade bindings in either order" {
    for ([_][]const u8{ "linear", "equal-power" }) |curve| {
        try expectFailure(parseOptions(&.{ "--context-at", "256", "mode", "true", "--crossfade-binding", "to-active", curve }), .invalid_arguments, .unsupported_target, null);
        try expectFailure(parseOptions(&.{ "--crossfade-binding", "to-active", curve, "--context-at", "256", "mode", "true" }), .invalid_arguments, .unsupported_target, null);
        const old = parseOptions(&.{ "--crossfade-binding", "to-active", curve, "--parameter-at", "0", "intensity", "0.5", "--state-at", "256", "active" });
        try t.expect(old.failure == null);
        try t.expectEqual(@as(usize, 1), old.preview_crossfade_binding_count);
    }
}

test "context option remains preview only with no aliases or equals grammar" {
    for ([_][]const u8{ "validate", "build", "new", "import", "inspect", "migrate" }) |command| {
        try expectFailure(arguments.parse(&.{ command, "project", "--context-at", "256", "mode", "true" }), .invalid_arguments, .unknown, 2);
    }
    for ([_][]const u8{ "--context-at=256", "--context_at", "--context", "--contexts-at" }) |flag| {
        try expectFailure(parseOptions(&.{ flag, "256", "mode", "true" }), .invalid_arguments, .unknown, 9);
    }
}

test "diagnostic scan owns all three context tokens and finds real duplicates" {
    const prefix = [_][]const u8{ "--diagnostics-json", "owned.json" } ++ basic;
    var argv: [arguments.max_tokens][]const u8 = undefined;
    @memcpy(argv[0..prefix.len], &prefix);
    const at = prefix.len;
    @memcpy(argv[at..][0..4], &[_][]const u8{ "--context-at", "--diagnostics-json", "mode", "true" });
    const frame = arguments.parse(argv[0 .. at + 4]);
    try expectFailure(frame, .invalid_arguments, .invalid_value, at + 1);
    try t.expectEqualStrings("owned.json", frame.report.?);
    argv[at + 1] = "256";
    argv[at + 2] = "--diagnostics-json";
    const name = arguments.parse(argv[0 .. at + 4]);
    try t.expect(name.failure == null);
    try t.expectEqualStrings("owned.json", name.report.?);
    try t.expectEqualStrings("--diagnostics-json", name.preview_requests[0].context);
    const missing = arguments.parse(argv[0 .. at + 3]);
    try expectFailure(missing, .invalid_arguments, .missing, at);
    try t.expectEqualStrings("owned.json", missing.report.?);
    argv[at + 2] = "mode";
    argv[at + 3] = "--diagnostics-json";
    const value = arguments.parse(argv[0 .. at + 4]);
    try t.expect(value.failure == null);
    try t.expectEqualStrings("owned.json", value.report.?);
    try t.expectEqualStrings("--diagnostics-json", value.preview_requests[0].context_value);
    argv[at + 4] = "--diagnostics-json";
    argv[at + 5] = "other.json";
    const duplicate = arguments.parse(argv[0 .. at + 6]);
    try expectFailure(duplicate, .invalid_arguments, .duplicate, at + 4);
    try t.expect(duplicate.report == null);
}

test "context keeps the shared finite request array and full token budget" {
    var argv: [arguments.max_tokens + 1][]const u8 = undefined;
    @memcpy(argv[0..basic.len], &basic);
    try t.expectEqual(@as(usize, 32), arguments.max_tokens);
    for (0..5) |index| {
        const at = basic.len + index * 4;
        @memcpy(argv[at..][0..4], &[_][]const u8{ "--context-at", "256", "mode", "true" });
    }
    @memcpy(argv[29..32], &[_][]const u8{ "--state-at", "256", "active" });
    const exact = arguments.parse(argv[0..arguments.max_tokens]);
    try t.expect(exact.failure == null);
    try t.expectEqual(@as(usize, 6), exact.preview_request_count);
    // The shared 31-slot request bound is unchanged. The 32-token upfront
    // budget prevents argv from reaching that guard, even with two-token requests.
    try t.expectEqual(@as(usize, 31), exact.preview_requests.len);
    for (exact.preview_requests[0..5]) |request| try t.expectEqual(.context, request.kind);
    try t.expectEqual(.state, exact.preview_requests[5].kind);
    argv[arguments.max_tokens] = "extra";
    try expectFailure(arguments.parse(&argv), .argument_limit, .extra, null);
    var reported: [arguments.max_tokens + 2][]const u8 = undefined;
    @memcpy(reported[0..2], &[_][]const u8{ "--diagnostics-json", "owned.json" });
    @memcpy(reported[2..], argv[0..arguments.max_tokens]);
    const over = arguments.parse(&reported);
    try expectFailure(over, .argument_limit, .extra, null);
    try t.expect(over.report == null);
}

test "context retains upfront token byte total byte and text limits" {
    const long: [arguments.max_token_bytes + 1]u8 = @splat('a');
    try expectFailure(parseOptions(&.{ "--context-at", "256", &long, "true" }), .argument_limit, .extra, 11);
    try expectFailure(parseOptions(&.{ "--context-at", "256", "mode", &long }), .argument_limit, .extra, 12);
    const full: [arguments.max_token_bytes]u8 = @splat('a');
    const bounded = parseOptions(&.{ "--context-at", "256", &full, &full });
    try t.expect(bounded.failure == null);
    try t.expectEqual(@as(usize, arguments.max_token_bytes), bounded.preview_requests[0].context.len);
    try t.expectEqual(@as(usize, arguments.max_token_bytes), bounded.preview_requests[0].context_value.len);
    try expectFailure(parseOptions(&.{ "--context-at", "256", &full, &full, "--context-at", "256", &full, &full }), .argument_limit, .extra, 16);
    for ([_][]const u8{ "bad\xff", "bad\n", "bad\x7f" }) |bad| {
        try expectFailure(parseOptions(&.{ "--context-at", "256", bad, "true" }), .invalid_text, .unsafe, 11);
        try expectFailure(parseOptions(&.{ "--context-at", "256", "mode", bad }), .invalid_text, .unsafe, 12);
    }
}

test "context omission preserves legacy modes flags and parameter validation" {
    for ([_][]const []const u8{
        &.{ "preview", "." },
        &.{ "preview", ".", "--into", "fresh", "--frames", "2048" },
        &.{ "preview", ".", "--runtime", "compatibility", "--into", "fresh", "--frames", "2048", "--state-at", "0", "idle" },
        &.{ "preview", ".", "--runtime", "v1", "--into", "fresh", "--frames", "2048" },
        &basic,
    }) |argv| try t.expect(arguments.parse(argv).failure == null);
    const bare = arguments.parse(&.{ "preview", "." });
    try t.expectEqual(.compatibility, bare.preview_runtime);
    try t.expect(!bare.preview_runtime_explicit);
    try t.expect(!bare.render_only);
    try t.expectEqual(.accepted_only, bare.preview_parameter_sampling);
    try expectFailure(parseOptions(&.{ "--runtime", "v1" }), .invalid_arguments, .duplicate, 9);
    try expectFailure(parseOptions(&.{"--render-only"}), .invalid_arguments, .duplicate, 9);
    for ([_][]const u8{ "", "nan", "inf", "1e999", "no-number" }) |value| {
        try expectFailure(parseOptions(&.{ "--parameter-at", "0", "intensity", value }), .invalid_arguments, .invalid_value, 12);
    }
}

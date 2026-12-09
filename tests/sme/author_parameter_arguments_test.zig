//! Bounded argv-only coverage. Source IDs and runtime behavior have other owners.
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

test "parameter arguments preserve borrowed names finite values and session bindings" {
    var parameter = [_]u8{ 'i', 'n', 't', 'e', 'n', 's', 'i', 't', 'y' };
    var layer = [_]u8{ 'm', 'u', 's', 'i', 'c' };
    const parsed = parseOptions(&.{ "--layer-gain-binding", &layer, &parameter, "--parameter-at", "0", &parameter, "-0.5" });
    try t.expect(parsed.failure == null);
    try t.expectEqual(@as(usize, 1), parsed.preview_request_count);
    try t.expectEqual(@as(usize, 1), parsed.preview_layer_gain_binding_count);
    const request = parsed.preview_requests[0];
    const binding = parsed.preview_layer_gain_bindings[0];
    try t.expectEqual(.parameter, request.kind);
    try t.expectEqual(@as(u32, 0), request.frame);
    try t.expectEqual(@as(f32, -0.5), request.value);
    try t.expectEqual(@as(usize, 12), request.argument_index);
    try t.expectEqual(@as(usize, 9), binding.argument_index);
    try t.expectEqualStrings("", request.state);
    try t.expect(request.parameter.ptr == parameter[0..].ptr);
    try t.expect(binding.parameter.ptr == parameter[0..].ptr);
    try t.expect(binding.layer.ptr == layer[0..].ptr);
    parameter[0] = 'I';
    layer[0] = 'M';
    try t.expectEqualStrings("Intensity", request.parameter);
    try t.expectEqualStrings("Music", binding.layer);
}

test "parameter values accept finite f32 without inventing parameter domain bounds" {
    for ([_]struct { text: []const u8, value: f32 }{
        .{ .text = "0", .value = 0 },
        .{ .text = "-0", .value = -0.0 },
        .{ .text = "+0.25", .value = 0.25 },
        .{ .text = "-8", .value = -8 },
        .{ .text = "1e-2", .value = 0.01 },
        .{ .text = "3.4028235e38", .value = std.math.floatMax(f32) },
    }) |case| {
        const parsed = parseOptions(&.{ "--parameter-at", "256", "intensity", case.text });
        try t.expect(parsed.failure == null);
        try t.expectEqual(case.value, parsed.preview_requests[0].value);
    }
}

test "parameter values reject NaN infinity overflow malformed and empty tokens" {
    for ([_][]const u8{ "nan", "NaN", "-nan", "inf", "Inf", "-inf", "+inf", "infinity", "Infinity", "1e999", "-1e999", "no-number", "1.2.3", "1e", "", "--diagnostics-json" }) |value| {
        try expectFailure(parseOptions(&.{ "--parameter-at", "0", "intensity", value }), .invalid_arguments, .invalid_value, 12);
    }
}

test "parameter and binding options own their missing and empty values" {
    for ([_][]const []const u8{
        &.{"--parameter-at"},
        &.{ "--parameter-at", "0" },
        &.{ "--parameter-at", "0", "intensity" },
        &.{"--layer-gain-binding"},
        &.{ "--layer-gain-binding", "music" },
    }) |options| try expectFailure(parseOptions(options), .invalid_arguments, .missing, 9);
    try expectFailure(parseOptions(&.{ "--parameter-at", "0", "", "1" }), .invalid_arguments, .empty, 11);
    try expectFailure(parseOptions(&.{ "--layer-gain-binding", "", "intensity" }), .invalid_arguments, .empty, 10);
    try expectFailure(parseOptions(&.{ "--layer-gain-binding", "music", "" }), .invalid_arguments, .empty, 11);
}

test "bindings reject duplicate layer writers while allowing shared parameters" {
    for ([_][]const u8{ "intensity", "other" }) |parameter| {
        const duplicate = parseOptions(&.{ "--layer-gain-binding", "music", "intensity", "--layer-gain-binding", "music", parameter });
        try expectFailure(duplicate, .invalid_arguments, .duplicate, 12);
        try t.expectEqual(@as(usize, 1), duplicate.preview_layer_gain_binding_count);
    }
    const shared = parseOptions(&.{ "--layer-gain-binding", "music", "intensity", "--layer-gain-binding", "drums", "intensity" });
    try t.expect(shared.failure == null);
    try t.expectEqual(@as(usize, 2), shared.preview_layer_gain_binding_count);
    try t.expectEqualStrings("music", shared.preview_layer_gain_bindings[0].layer);
    try t.expectEqualStrings("drums", shared.preview_layer_gain_bindings[1].layer);
}

test "new preview options require explicit V1 render-only and reject other commands" {
    for ([_][]const []const u8{
        &.{ "preview", ".", "--into", "fresh", "--frames", "2048", "--parameter-at", "0", "intensity", "1" },
        &.{ "preview", ".", "--into", "fresh", "--frames", "2048", "--layer-gain-binding", "music", "intensity" },
        &.{ "preview", ".", "--runtime", "compatibility", "--into", "fresh", "--frames", "2048", "--parameter-at", "0", "intensity", "1" },
        &.{ "preview", ".", "--runtime", "compatibility", "--render-only", "--into", "fresh", "--frames", "2048", "--layer-gain-binding", "music", "intensity" },
        &.{ "preview", ".", "--runtime", "v1", "--into", "fresh", "--frames", "2048", "--parameter-at", "0", "intensity", "1" },
        &.{ "preview", ".", "--runtime", "v1", "--into", "fresh", "--frames", "2048", "--layer-gain-binding", "music", "intensity" },
    }) |argv| try expectFailure(arguments.parse(argv), .invalid_arguments, .unsupported_target, null);
    for ([_][]const u8{ "validate", "build", "new", "import", "inspect", "migrate" }) |command| {
        try expectFailure(arguments.parse(&.{ command, "project", "--parameter-at", "0", "intensity", "1" }), .invalid_arguments, .unknown, 2);
        try expectFailure(arguments.parse(&.{ command, "project", "--layer-gain-binding", "music", "intensity" }), .invalid_arguments, .unknown, 2);
    }
    try t.expect(arguments.parse(&.{ "preview", ".", "--parameter-at", "0", "intensity", "1", "--layer-gain-binding", "music", "intensity", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2048" }).failure == null);
}

test "new preview options still require output and bounded frame count" {
    for ([_][]const []const u8{
        &.{ "preview", ".", "--runtime", "v1", "--render-only", "--parameter-at", "0", "intensity", "1" },
        &.{ "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--layer-gain-binding", "music", "intensity" },
        &.{ "preview", ".", "--runtime", "v1", "--render-only", "--frames", "2048", "--parameter-at", "0", "intensity", "1" },
    }) |argv| try expectFailure(arguments.parse(argv), .invalid_arguments, .missing, null);
    for ([_][]const u8{ "", "1", "-256", "+256", "256.0", "524544", "4294967296" }) |frame| {
        try expectFailure(parseOptions(&.{ "--parameter-at", frame, "intensity", "1" }), .invalid_arguments, .invalid_value, 10);
    }
    try expectFailure(parseOptions(&.{ "--parameter-at", "2048", "intensity", "1" }), .invalid_arguments, .invalid_value, 10);
    try expectFailure(parseOptions(&.{ "--parameter-at", "2304", "intensity", "1" }), .invalid_arguments, .invalid_value, 10);
}

test "parameter requests preserve stable argv order alongside every old request kind" {
    const parsed = parseOptions(&.{ "--state-at", "0", "idle", "--parameter-at", "0", "intensity", "0.25", "--pause-at", "256", "--parameter-at", "256", "intensity", "0.75", "--resume-at", "512", "--stop-at", "768" });
    try t.expect(parsed.failure == null);
    try t.expectEqual(@as(usize, 6), parsed.preview_request_count);
    const requests = parsed.preview_requests[0..parsed.preview_request_count];
    try t.expectEqual(.state, requests[0].kind);
    try t.expectEqualStrings("idle", requests[0].state);
    try t.expectEqual(.parameter, requests[1].kind);
    try t.expectEqual(@as(f32, 0.25), requests[1].value);
    try t.expectEqual(.pause, requests[2].kind);
    try t.expectEqual(.parameter, requests[3].kind);
    try t.expectEqual(@as(f32, 0.75), requests[3].value);
    try t.expectEqual(.@"resume", requests[4].kind);
    try t.expectEqual(.stop, requests[5].kind);
    try expectFailure(parseOptions(&.{ "--state-at", "512", "idle", "--parameter-at", "256", "intensity", "1" }), .invalid_arguments, .invalid_value, 13);
    try expectFailure(parseOptions(&.{ "--parameter-at", "512", "intensity", "1", "--pause-at", "256" }), .invalid_arguments, .invalid_value, 14);
    try expectFailure(parseOptions(&.{ "--parameter-at", "512", "intensity", "1", "--parameter-at", "256", "intensity", "0" }), .invalid_arguments, .invalid_value, 14);
    const interleaved = parseOptions(&.{ "--parameter-at", "0", "intensity", "0", "--layer-gain-binding", "music", "intensity", "--state-at", "256", "idle" });
    try t.expect(interleaved.failure == null);
    try t.expectEqual(@as(usize, 2), interleaved.preview_request_count);
}

test "new preview IDs remain opaque to argv parsing and may spell options" {
    const parsed = parseOptions(&.{ "--parameter-at", "0", "not/a:source id", "1", "--layer-gain-binding", "--parameter-at", "--runtime" });
    try t.expect(parsed.failure == null);
    try t.expectEqualStrings("not/a:source id", parsed.preview_requests[0].parameter);
    try t.expectEqualStrings("--parameter-at", parsed.preview_layer_gain_bindings[0].layer);
    try t.expectEqualStrings("--runtime", parsed.preview_layer_gain_bindings[0].parameter);
}

test "diagnostic scan respects all three parameter-at owned tokens" {
    const frame = arguments.parse(&.{ "--diagnostics-json", "owned.json", "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2048", "--parameter-at", "--diagnostics-json", "intensity", "1" });
    try expectFailure(frame, .invalid_arguments, .invalid_value, 12);
    try t.expectEqualStrings("owned.json", frame.report.?);
    const parameter = arguments.parse(&.{ "--diagnostics-json", "owned.json", "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2048", "--parameter-at", "0", "--diagnostics-json", "1" });
    try t.expect(parameter.failure == null);
    try t.expectEqualStrings("owned.json", parameter.report.?);
    try t.expectEqualStrings("--diagnostics-json", parameter.preview_requests[0].parameter);
    const value = arguments.parse(&.{ "--diagnostics-json", "owned.json", "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2048", "--parameter-at", "0", "intensity", "--diagnostics-json" });
    try expectFailure(value, .invalid_arguments, .invalid_value, 14);
    try t.expectEqualStrings("owned.json", value.report.?);
}

test "diagnostic scan respects both binding values and rejects actual duplicate report flags" {
    const parsed = arguments.parse(&.{ "--diagnostics-json", "owned.json", "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2048", "--layer-gain-binding", "--diagnostics-json", "--diagnostics-json" });
    try t.expect(parsed.failure == null);
    try t.expectEqualStrings("owned.json", parsed.report.?);
    try t.expectEqualStrings("--diagnostics-json", parsed.preview_layer_gain_bindings[0].layer);
    try t.expectEqualStrings("--diagnostics-json", parsed.preview_layer_gain_bindings[0].parameter);
    const duplicate_parameter = arguments.parse(&.{ "--diagnostics-json", "owned.json", "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2048", "--parameter-at", "0", "--diagnostics-json", "1", "--diagnostics-json", "other.json" });
    try expectFailure(duplicate_parameter, .invalid_arguments, .duplicate, 15);
    try t.expect(duplicate_parameter.report == null);
    const duplicate_binding = arguments.parse(&.{ "--diagnostics-json", "owned.json", "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2048", "--layer-gain-binding", "music", "--diagnostics-json", "--diagnostics-json", "other.json" });
    try expectFailure(duplicate_binding, .invalid_arguments, .duplicate, 14);
    try t.expect(duplicate_binding.report == null);
}

test "full argv budget includes diagnostic prefix and bounded binding capacity" {
    var argv: [arguments.max_tokens + 1][]const u8 = undefined;
    argv[0] = "--diagnostics-json";
    argv[1] = "owned.json";
    @memcpy(argv[2..][0..basic.len], &basic);
    const layers = [_][]const u8{ "one", "two", "three", "four", "five", "six", "seven", "eight" };
    try t.expectEqual(@as(usize, 7), arguments.max_preview_layer_gain_bindings);
    for (layers[0..7], 0..) |layer, index| {
        const at = 2 + basic.len + index * 3;
        argv[at] = "--layer-gain-binding";
        argv[at + 1] = layer;
        argv[at + 2] = "intensity";
    }
    const exact = arguments.parse(argv[0..arguments.max_tokens]);
    try t.expect(exact.failure == null);
    try t.expectEqualStrings("owned.json", exact.report.?);
    try t.expectEqual(@as(usize, 7), exact.preview_layer_gain_binding_count);
    argv[arguments.max_tokens] = "--render-only";
    const over = arguments.parse(&argv);
    try expectFailure(over, .argument_limit, .extra, null);
    try t.expect(over.report == null);
    argv[0] = "preview";
    argv[1] = ".";
    for (layers, 0..) |layer, index| {
        const at = 2 + index * 3;
        argv[at] = "--layer-gain-binding";
        argv[at + 1] = layer;
        argv[at + 2] = "intensity";
    }
    try expectFailure(arguments.parse(argv[0..26]), .argument_limit, .extra, 23);
}

test "full argv request budget still counts every parameter token" {
    var argv: [arguments.max_tokens + 1][]const u8 = undefined;
    @memcpy(argv[0..basic.len], &basic);
    for (0..5) |index| {
        const at = basic.len + index * 4;
        @memcpy(argv[at..][0..4], &[_][]const u8{ "--parameter-at", "0", "intensity", "1" });
    }
    @memcpy(argv[29..32], &[_][]const u8{ "--state-at", "0", "idle" });
    const exact = arguments.parse(argv[0..arguments.max_tokens]);
    try t.expect(exact.failure == null);
    try t.expectEqual(@as(usize, 6), exact.preview_request_count);
    argv[32] = "--render-only";
    try expectFailure(arguments.parse(&argv), .argument_limit, .extra, null);
}

test "new borrowed arguments remain subject to upfront byte and text limits" {
    const long: [arguments.max_token_bytes + 1]u8 = @splat('a');
    try expectFailure(parseOptions(&.{ "--parameter-at", "0", &long, "1" }), .argument_limit, .extra, 11);
    try expectFailure(parseOptions(&.{ "--layer-gain-binding", &long, "intensity" }), .argument_limit, .extra, 10);
    try expectFailure(parseOptions(&.{ "--parameter-at", "0", "bad\xff", "1" }), .invalid_text, .unsafe, 11);
    try expectFailure(parseOptions(&.{ "--layer-gain-binding", "music", "bad\n" }), .invalid_text, .unsafe, 11);
    const full: [arguments.max_token_bytes]u8 = @splat('a');
    try expectFailure(parseOptions(&.{ "--parameter-at", "0", &full, "1", "--layer-gain-binding", &full, &full, "--state-at", "0", &full }), .argument_limit, .extra, 18);
}

test "old preview modes flags and option-shaped state IDs retain their behavior" {
    try t.expect(arguments.parse(&.{ "preview", "." }).failure == null);
    const compatibility = arguments.parse(&.{ "preview", ".", "--runtime", "compatibility", "--into", "fresh", "--frames", "2048", "--state-at", "0", "idle", "--pause-at", "256", "--resume-at", "512", "--stop-at", "768" });
    try t.expect(compatibility.failure == null);
    try t.expectEqual(.compatibility, compatibility.preview_runtime);
    try t.expectEqual(@as(usize, 4), compatibility.preview_request_count);
    try t.expectEqual(@as(usize, 0), compatibility.preview_layer_gain_binding_count);
    try t.expect(arguments.parse(&.{ "preview", ".", "--runtime", "v1", "--into", "fresh", "--frames", "2048" }).failure == null);
    const old_owned = arguments.parse(&.{ "--diagnostics-json", "owned.json", "preview", ".", "--into", "fresh", "--frames", "2048", "--state-at", "0", "--diagnostics-json" });
    try t.expect(old_owned.failure == null);
    try t.expectEqualStrings("--diagnostics-json", old_owned.preview_requests[0].state);
    try t.expectEqualStrings("owned.json", old_owned.report.?);
    try expectFailure(parseOptions(&.{ "--runtime", "v1" }), .invalid_arguments, .duplicate, 9);
    try expectFailure(parseOptions(&.{"--render-only"}), .invalid_arguments, .duplicate, 9);
    try expectFailure(parseOptions(&.{ "--state-at", "256", "idle", "--pause-at", "0" }), .invalid_arguments, .invalid_value, 13);
}

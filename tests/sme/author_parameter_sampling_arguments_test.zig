//! Sampling is a bounded CLI scalar; source and smoothing semantics remain in core.
const std = @import("std");
const cli = @import("sme-authoring-cli");
const arguments = cli.arguments;
const t = std.testing;
const basic = [_][]const u8{ "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2048" };
const modes = [_][]const u8{ "accepted-only", "observed-control-v1" };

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

test "sampling omission preserves accepted-only and every old preview mode" {
    for ([_][]const []const u8{
        &.{ "preview", "." },
        &.{ "preview", ".", "--into", "fresh", "--frames", "2048" },
        &.{ "preview", ".", "--runtime", "compatibility", "--into", "fresh", "--frames", "2048", "--state-at", "0", "idle" },
        &.{ "preview", ".", "--runtime", "v1", "--into", "fresh", "--frames", "2048" },
        &basic,
    }) |argv| {
        const parsed = arguments.parse(argv);
        try t.expect(parsed.failure == null);
        try t.expectEqual(.accepted_only, parsed.preview_parameter_sampling);
        try t.expect(!parsed.preview_parameter_sampling_explicit);
        try t.expectEqual(@as(?usize, null), parsed.preview_parameter_sampling_index);
    }
    const bound = parseOptions(&.{ "--layer-gain-binding", "music", "intensity" });
    try t.expect(bound.failure == null);
    try t.expectEqual(.accepted_only, bound.preview_parameter_sampling);
    try t.expect(!bound.preview_parameter_sampling_explicit);
    try t.expect(@TypeOf(bound.preview_parameter_sampling) == @FieldType(cli.preview_v1.configuration.LayerConfig, "parameter_sampling"));
}

test "sampling accepts exactly both modes before or after explicit bindings" {
    for (modes, 0..) |mode, mode_index| {
        const before = parseOptions(&.{ "--parameter-sampling", mode, "--layer-gain-binding", "music", "intensity" });
        const after = parseOptions(&.{ "--layer-gain-binding", "music", "intensity", "--parameter-sampling", mode });
        for ([_]arguments.Invocation{ before, after }) |parsed| {
            try t.expect(parsed.failure == null);
            try t.expect(parsed.preview_parameter_sampling_explicit);
            const expected: @TypeOf(parsed.preview_parameter_sampling) = if (mode_index == 0) .accepted_only else .observed_control_v1;
            try t.expectEqual(expected, parsed.preview_parameter_sampling);
            try t.expectEqual(@as(usize, 1), parsed.preview_layer_gain_binding_count);
            try t.expectEqual(@as(usize, 0), parsed.preview_request_count);
        }
        try t.expectEqual(@as(?usize, 9), before.preview_parameter_sampling_index);
        try t.expectEqual(@as(?usize, 12), after.preview_parameter_sampling_index);
        const first = arguments.parse(&.{ "preview", ".", "--parameter-sampling", mode, "--layer-gain-binding", "music", "intensity", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2048" });
        try t.expect(first.failure == null);
        try t.expectEqual(@as(?usize, 2), first.preview_parameter_sampling_index);
    }
}

test "sampling rejects missing empty unknown and option-shaped values at their owner" {
    try expectFailure(parseOptions(&.{"--parameter-sampling"}), .invalid_arguments, .missing, 9);
    for ([_][]const u8{ "", "unknown", "accepted_only", "observed_control_v1", "observed-control", "Accepted-only", "--runtime", "--render-only", "--parameter-sampling", "--diagnostics-json" }) |value| {
        const parsed = parseOptions(&.{ "--parameter-sampling", value, "--layer-gain-binding", "music", "intensity" });
        try expectFailure(parsed, .invalid_arguments, .invalid_value, 10);
        try t.expect(parsed.preview_parameter_sampling_explicit);
        try t.expectEqual(@as(?usize, 9), parsed.preview_parameter_sampling_index);
    }
}

test "sampling duplicate flags fail at the second flag before consuming its value" {
    for (modes) |first| {
        for (modes) |second| {
            try expectFailure(parseOptions(&.{ "--parameter-sampling", first, "--layer-gain-binding", "music", "intensity", "--parameter-sampling", second }), .invalid_arguments, .duplicate, 14);
        }
        try expectFailure(parseOptions(&.{ "--parameter-sampling", first, "--parameter-sampling" }), .invalid_arguments, .duplicate, 11);
        try expectFailure(parseOptions(&.{ "--parameter-sampling", first, "--parameter-sampling", "" }), .invalid_arguments, .duplicate, 11);
    }
}

test "both explicit sampling modes require explicit V1 render-only" {
    for (modes) |mode| {
        for ([_][]const []const u8{
            &.{ "preview", ".", "--parameter-sampling", mode, "--into", "fresh", "--frames", "2048" },
            &.{ "preview", ".", "--parameter-sampling", mode, "--layer-gain-binding", "music", "intensity", "--into", "fresh", "--frames", "2048" },
            &.{ "preview", ".", "--parameter-sampling", mode, "--runtime", "compatibility", "--render-only", "--layer-gain-binding", "music", "intensity", "--into", "fresh", "--frames", "2048" },
            &.{ "preview", ".", "--parameter-sampling", mode, "--render-only", "--layer-gain-binding", "music", "intensity", "--into", "fresh", "--frames", "2048" },
            &.{ "preview", ".", "--parameter-sampling", mode, "--runtime", "v1", "--layer-gain-binding", "music", "intensity", "--into", "fresh", "--frames", "2048" },
        }) |argv| try expectFailure(arguments.parse(argv), .invalid_arguments, .unsupported_target, 2);
    }
}

test "both explicit sampling modes require a binding even with parameter requests" {
    for (modes) |mode| {
        try expectFailure(parseOptions(&.{ "--parameter-sampling", mode }), .invalid_arguments, .missing, 9);
        try expectFailure(parseOptions(&.{ "--parameter-sampling", mode, "--parameter-at", "0", "intensity", "1" }), .invalid_arguments, .missing, 9);
        const reported = arguments.parse(&.{ "--diagnostics-json", "owned.json", "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2048", "--parameter-sampling", mode });
        try expectFailure(reported, .invalid_arguments, .missing, 11);
        try t.expectEqualStrings("owned.json", reported.report.?);
    }
}

test "sampling preserves required output frames and chronological requests" {
    for ([_][]const []const u8{
        &.{ "preview", ".", "--runtime", "v1", "--render-only", "--parameter-sampling", "observed-control-v1", "--layer-gain-binding", "music", "intensity" },
        &.{ "preview", ".", "--runtime", "v1", "--render-only", "--parameter-sampling", "observed-control-v1", "--layer-gain-binding", "music", "intensity", "--into", "fresh" },
        &.{ "preview", ".", "--runtime", "v1", "--render-only", "--parameter-sampling", "observed-control-v1", "--layer-gain-binding", "music", "intensity", "--frames", "2048" },
    }) |argv| try expectFailure(arguments.parse(argv), .invalid_arguments, .missing, null);
    try expectFailure(parseOptions(&.{ "--parameter-sampling", "observed-control-v1", "--layer-gain-binding", "music", "intensity", "--parameter-at", "2048", "intensity", "1" }), .invalid_arguments, .invalid_value, 15);
    try expectFailure(parseOptions(&.{ "--parameter-sampling", "observed-control-v1", "--layer-gain-binding", "music", "intensity", "--parameter-at", "256", "intensity", "1", "--pause-at", "0" }), .invalid_arguments, .invalid_value, 19);
}

test "sampling is preview-only and adds no aliases or equals grammar" {
    for ([_][]const u8{ "validate", "build", "new", "import", "inspect", "migrate" }) |command| {
        try expectFailure(arguments.parse(&.{ command, "project", "--parameter-sampling", "observed-control-v1" }), .invalid_arguments, .unknown, 2);
    }
    for ([_][]const u8{ "--parameter-sampling=accepted-only", "--parameter-sampling=observed-control-v1", "--parameter_sampling", "--sampling" }) |flag| {
        try expectFailure(parseOptions(&.{ flag, "observed-control-v1" }), .invalid_arguments, .unknown, 9);
    }
}

test "diagnostic scan gives sampling its value and detects real report duplicates" {
    const owned = arguments.parse(&.{ "--diagnostics-json", "owned.json", "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2048", "--parameter-sampling", "--diagnostics-json" });
    try expectFailure(owned, .invalid_arguments, .invalid_value, 12);
    try t.expectEqualStrings("owned.json", owned.report.?);
    const duplicate = arguments.parse(&.{ "--diagnostics-json", "owned.json", "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2048", "--parameter-sampling", "accepted-only", "--diagnostics-json", "other.json" });
    try expectFailure(duplicate, .invalid_arguments, .duplicate, 13);
    try t.expect(duplicate.report == null);
    const ids = arguments.parse(&.{ "--diagnostics-json", "owned.json", "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2048", "--layer-gain-binding", "--parameter-sampling", "--diagnostics-json", "--parameter-at", "0", "--parameter-sampling", "1", "--state-at", "0", "--parameter-sampling" });
    try t.expect(ids.failure == null);
    try t.expect(!ids.preview_parameter_sampling_explicit);
    try t.expectEqualStrings("--parameter-sampling", ids.preview_layer_gain_bindings[0].layer);
    try t.expectEqualStrings("--diagnostics-json", ids.preview_layer_gain_bindings[0].parameter);
    try t.expectEqualStrings("--parameter-sampling", ids.preview_requests[0].parameter);
    try t.expectEqualStrings("--parameter-sampling", ids.preview_requests[1].state);
}

test "sampling keeps the full 32-token budget and existing binding capacity" {
    var argv: [arguments.max_tokens + 1][]const u8 = undefined;
    @memcpy(argv[0..basic.len], &basic);
    @memcpy(argv[basic.len..][0..2], &[_][]const u8{ "--parameter-sampling", "observed-control-v1" });
    const layers = [_][]const u8{ "one", "two", "three", "four", "five", "six", "seven" };
    try t.expectEqual(@as(usize, 32), arguments.max_tokens);
    try t.expectEqual(@as(usize, 7), arguments.max_preview_layer_gain_bindings);
    for (layers, 0..) |layer, index| {
        const at = basic.len + 2 + index * 3;
        @memcpy(argv[at..][0..3], &[_][]const u8{ "--layer-gain-binding", layer, "intensity" });
    }
    const exact = arguments.parse(argv[0..arguments.max_tokens]);
    try t.expect(exact.failure == null);
    try t.expectEqual(@as(usize, 7), exact.preview_layer_gain_binding_count);
    try t.expectEqual(.observed_control_v1, exact.preview_parameter_sampling);
    argv[arguments.max_tokens] = "--render-only";
    try expectFailure(arguments.parse(&argv), .argument_limit, .extra, null);
    var reported: [arguments.max_tokens + 2][]const u8 = undefined;
    @memcpy(reported[0..2], &[_][]const u8{ "--diagnostics-json", "owned.json" });
    @memcpy(reported[2..], argv[0..arguments.max_tokens]);
    const over = arguments.parse(&reported);
    try expectFailure(over, .argument_limit, .extra, null);
    try t.expect(over.report == null);
}

test "sampling values and bindings retain upfront byte and text limits" {
    const long: [arguments.max_token_bytes + 1]u8 = @splat('a');
    try expectFailure(parseOptions(&.{ "--parameter-sampling", &long }), .argument_limit, .extra, 10);
    const full: [arguments.max_token_bytes]u8 = @splat('a');
    try expectFailure(parseOptions(&.{ "--parameter-sampling", &full }), .invalid_arguments, .invalid_value, 10);
    for ([_][]const u8{ "bad\xff", "bad\n", "bad\x7f" }) |value| {
        try expectFailure(parseOptions(&.{ "--parameter-sampling", value }), .invalid_text, .unsafe, 10);
    }
    try expectFailure(parseOptions(&.{ "--parameter-sampling", "observed-control-v1", "--layer-gain-binding", &long, "intensity" }), .argument_limit, .extra, 12);
    try expectFailure(parseOptions(&.{ "--parameter-sampling", "observed-control-v1", "--layer-gain-binding", &full, &full, "--layer-gain-binding", &full, &full }), .argument_limit, .extra, 16);
}

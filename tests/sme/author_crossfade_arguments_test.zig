//! Bounded CLI crossfade grammar; transition resolution stays in the compiler.
const std = @import("std");
const cli = @import("sme-authoring-cli");
const arguments = cli.arguments;
const t = std.testing;
const basic = [_][]const u8{ "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2048" };
const curves = [_][]const u8{ "linear", "equal-power" };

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

test "crossfade parses both public runtime curves and borrows transition names" {
    var name = [_]u8{ 't', 'o', '-', 'a', 'c', 't', 'i', 'v', 'e' };
    const RuntimeBinding = std.meta.Child(@FieldType(@FieldType(cli.preview_v1.configuration.Config, "crossfade"), "bindings"));
    try t.expect(@FieldType(arguments.PreviewCrossfadeBinding, "curve") == @FieldType(RuntimeBinding, "curve"));
    for (curves, 0..) |curve, index| {
        const parsed = parseOptions(&.{ "--crossfade-binding", &name, curve });
        try t.expect(parsed.failure == null);
        try t.expectEqual(@as(usize, 1), parsed.preview_crossfade_binding_count);
        const binding = parsed.preview_crossfade_bindings[0];
        try t.expect(binding.transition.ptr == name[0..].ptr);
        try t.expectEqualStrings(&name, binding.transition);
        const expected: @TypeOf(binding.curve) = if (index == 0) .linear else .equal_power;
        try t.expectEqual(expected, binding.curve);
        try t.expectEqual(@as(usize, basic.len), binding.argument_index);
        try t.expectEqual(@as(usize, 0), parsed.preview_layer_gain_binding_count);
        try t.expectEqual(@as(usize, 0), parsed.preview_request_count);
        try t.expectEqual(.accepted_only, parsed.preview_parameter_sampling);
    }
}

test "crossfade omission preserves defaults and legacy preview modes" {
    for ([_][]const []const u8{
        &.{ "preview", "." },
        &.{ "preview", ".", "--into", "fresh", "--frames", "2048" },
        &.{ "preview", ".", "--runtime", "compatibility", "--into", "fresh", "--frames", "2048", "--state-at", "0", "idle" },
        &.{ "preview", ".", "--runtime", "v1", "--into", "fresh", "--frames", "2048" },
        &basic,
    }) |argv| {
        const parsed = arguments.parse(argv);
        try t.expect(parsed.failure == null);
        try t.expectEqual(@as(usize, 0), parsed.preview_crossfade_binding_count);
        try t.expectEqual(.accepted_only, parsed.preview_parameter_sampling);
    }
    const bare = arguments.parse(&.{ "preview", "." });
    try t.expectEqual(.compatibility, bare.preview_runtime);
    try t.expect(!bare.preview_runtime_explicit);
    try t.expect(!bare.render_only);
    const bound = parseOptions(&.{ "--layer-gain-binding", "music", "intensity" });
    try t.expect(bound.failure == null);
    try t.expectEqual(@as(usize, 0), bound.preview_crossfade_binding_count);
    try t.expectEqual(@as(usize, 1), bound.preview_layer_gain_binding_count);
}

test "crossfade bindings repeat in order and can precede required mode options" {
    const parsed = arguments.parse(&.{ "preview", ".", "--crossfade-binding", "to-active", "equal-power", "--runtime", "v1", "--crossfade-binding", "to-idle", "linear", "--into", "fresh", "--frames", "2048", "--render-only" });
    try t.expect(parsed.failure == null);
    try t.expectEqual(@as(usize, 2), parsed.preview_crossfade_binding_count);
    try t.expectEqualStrings("to-active", parsed.preview_crossfade_bindings[0].transition);
    try t.expectEqual(.equal_power, parsed.preview_crossfade_bindings[0].curve);
    try t.expectEqual(@as(usize, 2), parsed.preview_crossfade_bindings[0].argument_index);
    try t.expectEqualStrings("to-idle", parsed.preview_crossfade_bindings[1].transition);
    try t.expectEqual(.linear, parsed.preview_crossfade_bindings[1].curve);
    try t.expectEqual(@as(usize, 7), parsed.preview_crossfade_bindings[1].argument_index);
}

test "crossfade arity empty values and unknown curves identify exact tokens" {
    try expectFailure(parseOptions(&.{"--crossfade-binding"}), .invalid_arguments, .missing, 9);
    try expectFailure(parseOptions(&.{ "--crossfade-binding", "to-active" }), .invalid_arguments, .missing, 9);
    try expectFailure(parseOptions(&.{ "--crossfade-binding", "", "linear" }), .invalid_arguments, .empty, 10);
    try expectFailure(parseOptions(&.{ "--crossfade-binding", "to-active", "" }), .invalid_arguments, .empty, 11);
    for ([_][]const u8{ "unknown", "equal_power", "equalpower", "Linear", "Equal-power", "linear ", " linear", "0", "--runtime", "--render-only", "--crossfade-binding", "--diagnostics-json" }) |curve| {
        try expectFailure(parseOptions(&.{ "--crossfade-binding", "to-active", curve }), .invalid_arguments, .invalid_value, 11);
    }
    try expectFailure(parseOptions(&.{ "--crossfade-binding", "to-active", "linear", "extra" }), .invalid_arguments, .extra, 12);
}

test "crossfade duplicate transitions fail regardless of their chosen curve" {
    for (curves) |first| {
        for (curves) |second| {
            const parsed = parseOptions(&.{ "--crossfade-binding", "to-active", first, "--crossfade-binding", "to-active", second });
            try expectFailure(parsed, .invalid_arguments, .duplicate, 12);
            try t.expectEqual(@as(usize, 1), parsed.preview_crossfade_binding_count);
        }
    }
    const separated = parseOptions(&.{ "--crossfade-binding", "to-active", "linear", "--state-at", "0", "active", "--crossfade-binding", "to-active", "equal-power" });
    try expectFailure(separated, .invalid_arguments, .duplicate, 15);
    // The CLI compares exact source names, leaving identifier grammar and
    // source resolution to their existing owners.
    const distinct = parseOptions(&.{ "--crossfade-binding", "to-active", "linear", "--crossfade-binding", "To-active", "equal-power" });
    try t.expect(distinct.failure == null);
}

test "crossfade requires explicit V1 render only and complete capture options" {
    for (curves) |curve| {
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
            @memcpy(argv[prefix.len..][0..3], &[_][]const u8{ "--crossfade-binding", "to-active", curve });
            try expectFailure(arguments.parse(argv[0 .. prefix.len + 3]), .invalid_arguments, .unsupported_target, null);
        }
        for ([_][]const []const u8{
            &.{ "preview", ".", "--runtime", "v1", "--render-only", "--crossfade-binding", "to-active", curve },
            &.{ "preview", ".", "--runtime", "v1", "--render-only", "--crossfade-binding", "to-active", curve, "--into", "fresh" },
            &.{ "preview", ".", "--runtime", "v1", "--render-only", "--crossfade-binding", "to-active", curve, "--frames", "2048" },
        }) |argv| try expectFailure(arguments.parse(argv), .invalid_arguments, .missing, null);
    }
}

test "crossfade accepts no other commands aliases or equals grammar" {
    for ([_][]const u8{ "new", "validate", "import", "build", "inspect", "migrate" }) |command| {
        try expectFailure(arguments.parse(&.{ command, "project", "--crossfade-binding", "to-active", "linear" }), .invalid_arguments, .unknown, 2);
    }
    for ([_][]const u8{ "--crossfade-binding=to-active", "--crossfade_binding", "--crossfade", "--crossfade-bindings" }) |flag| {
        try expectFailure(parseOptions(&.{ flag, "to-active", "linear" }), .invalid_arguments, .unknown, 9);
    }
}

test "crossfade keeps layer gain sampling and request validation independent" {
    const mixed = parseOptions(&.{ "--crossfade-binding", "to-active", "equal-power", "--layer-gain-binding-frames", "music", "intensity", "1", "257", "--parameter-sampling", "observed-control-v1", "--parameter-at", "0", "intensity", "0.5", "--state-at", "256", "active" });
    try t.expect(mixed.failure == null);
    try t.expectEqual(@as(usize, 1), mixed.preview_crossfade_binding_count);
    try t.expectEqual(@as(usize, 1), mixed.preview_layer_gain_binding_count);
    try t.expectEqual(@as(u64, 1), mixed.preview_layer_gain_bindings[0].attack_frames);
    try t.expectEqual(@as(u64, 257), mixed.preview_layer_gain_bindings[0].release_frames);
    try t.expectEqual(.observed_control_v1, mixed.preview_parameter_sampling);
    try t.expectEqual(@as(usize, 2), mixed.preview_request_count);
    // A crossfade binding cannot satisfy layer-gain sampling's required binding.
    try expectFailure(parseOptions(&.{ "--parameter-sampling", "accepted-only", "--crossfade-binding", "to-active", "linear" }), .invalid_arguments, .missing, 9);
    try expectFailure(parseOptions(&.{ "--crossfade-binding", "to-active", "linear", "--state-at", "2048", "active" }), .invalid_arguments, .invalid_value, 13);
    try expectFailure(parseOptions(&.{ "--crossfade-binding", "to-active", "linear", "--state-at", "256", "active", "--pause-at", "0" }), .invalid_arguments, .invalid_value, 16);
}

test "diagnostic scan honors both crossfade values and genuine report duplicates" {
    const prefix = [_][]const u8{ "--diagnostics-json", "owned.json" } ++ basic;
    var argv: [arguments.max_tokens][]const u8 = undefined;
    @memcpy(argv[0..prefix.len], &prefix);
    const at = prefix.len;
    @memcpy(argv[at..][0..3], &[_][]const u8{ "--crossfade-binding", "--diagnostics-json", "linear" });
    const parsed = arguments.parse(argv[0 .. at + 3]);
    try t.expect(parsed.failure == null);
    try t.expectEqualStrings("owned.json", parsed.report.?);
    try t.expectEqualStrings("--diagnostics-json", parsed.preview_crossfade_bindings[0].transition);
    argv[at + 2] = "--diagnostics-json";
    const bad_curve = arguments.parse(argv[0 .. at + 3]);
    try expectFailure(bad_curve, .invalid_arguments, .invalid_value, at + 2);
    try t.expectEqualStrings("owned.json", bad_curve.report.?);
    const missing_curve = arguments.parse(argv[0 .. at + 2]);
    try expectFailure(missing_curve, .invalid_arguments, .missing, at);
    try t.expectEqualStrings("owned.json", missing_curve.report.?);
    argv[at + 2] = "equal-power";
    argv[at + 3] = "--diagnostics-json";
    argv[at + 4] = "other.json";
    const duplicate = arguments.parse(argv[0 .. at + 5]);
    try expectFailure(duplicate, .invalid_arguments, .duplicate, at + 3);
    try t.expect(duplicate.report == null);
    for ([_][]const u8{ "--runtime", "--render-only", "--crossfade-binding", "--parameter-sampling", "--layer-gain-binding-frames" }) |name| {
        const option_name = parseOptions(&.{ "--crossfade-binding", name, "linear" });
        try t.expect(option_name.failure == null);
        try t.expectEqualStrings(name, option_name.preview_crossfade_bindings[0].transition);
    }
    const other_ids = arguments.parse(&.{ "--diagnostics-json", "owned.json", "preview", ".", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2048", "--layer-gain-binding", "--crossfade-binding", "--diagnostics-json", "--state-at", "0", "--crossfade-binding", "--parameter-at", "0", "--crossfade-binding", "1" });
    try t.expect(other_ids.failure == null);
    try t.expectEqual(@as(usize, 0), other_ids.preview_crossfade_binding_count);
    try t.expectEqualStrings("--crossfade-binding", other_ids.preview_layer_gain_bindings[0].layer);
    try t.expectEqualStrings("--crossfade-binding", other_ids.preview_requests[0].state);
    try t.expectEqualStrings("--crossfade-binding", other_ids.preview_requests[1].parameter);
}

test "crossfade retains seven binding capacity and full 32 token budget" {
    try t.expectEqual(@as(usize, 32), arguments.max_tokens);
    try t.expectEqual(@as(usize, 7), arguments.max_preview_crossfade_bindings);
    const names = [_][]const u8{ "one", "two", "three", "four", "five", "six", "seven" };
    const prefix = [_][]const u8{ "--diagnostics-json", "owned.json" } ++ basic;
    var argv: [arguments.max_tokens + 1][]const u8 = undefined;
    @memcpy(argv[0..prefix.len], &prefix);
    for (names, 0..) |name, index| {
        const at = prefix.len + index * 3;
        @memcpy(argv[at..][0..3], &[_][]const u8{ "--crossfade-binding", name, curves[index % 2] });
    }
    const exact = arguments.parse(argv[0..arguments.max_tokens]);
    try t.expect(exact.failure == null);
    try t.expectEqual(@as(usize, 7), exact.preview_crossfade_binding_count);
    try t.expectEqualStrings("owned.json", exact.report.?);
    argv[arguments.max_tokens] = "extra";
    const over = arguments.parse(&argv);
    try expectFailure(over, .argument_limit, .extra, null);
    try t.expect(over.report == null);
    // Omit the mode options to reach the capacity guard within the token cap.
    argv[0] = "preview";
    argv[1] = ".";
    for (names, 0..) |name, index| {
        const at = 2 + index * 3;
        @memcpy(argv[at..][0..3], &[_][]const u8{ "--crossfade-binding", name, "linear" });
    }
    @memcpy(argv[23..26], &[_][]const u8{ "--crossfade-binding", "eight", "equal-power" });
    try expectFailure(arguments.parse(argv[0..26]), .argument_limit, .extra, 23);
}

test "crossfade applies byte and text limits before interpreting bindings" {
    const long: [arguments.max_token_bytes + 1]u8 = @splat('a');
    try expectFailure(parseOptions(&.{ "--crossfade-binding", &long, "linear" }), .argument_limit, .extra, 10);
    try expectFailure(parseOptions(&.{ "--crossfade-binding", "to-active", &long }), .argument_limit, .extra, 11);
    const full: [arguments.max_token_bytes]u8 = @splat('a');
    const bounded = parseOptions(&.{ "--crossfade-binding", &full, "linear" });
    try t.expect(bounded.failure == null);
    try t.expectEqual(@as(usize, arguments.max_token_bytes), bounded.preview_crossfade_bindings[0].transition.len);
    try expectFailure(parseOptions(&.{ "--crossfade-binding", "to-active", &full }), .invalid_arguments, .invalid_value, 11);
    for ([_][]const u8{ "bad\xff", "bad\n", "bad\x7f" }) |bad| {
        try expectFailure(parseOptions(&.{ "--crossfade-binding", bad, "linear" }), .invalid_text, .unsafe, 10);
        try expectFailure(parseOptions(&.{ "--crossfade-binding", "to-active", bad }), .invalid_text, .unsafe, 11);
    }
    try expectFailure(parseOptions(&.{ "--crossfade-binding", &full, "linear", "--crossfade-binding", &full, "linear", "--crossfade-binding", &full, "linear", "--crossfade-binding", &full, "linear" }), .argument_limit, .extra, 19);
}

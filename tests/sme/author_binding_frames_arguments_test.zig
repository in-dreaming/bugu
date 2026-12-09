//! CLI frame-duration grammar and token ownership, independent of runtime DSP.
const std = @import("std");
const cli = @import("sme-authoring-cli");
const arguments = cli.arguments;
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

test "binding frames preserve borrowed IDs and full unsigned duration range without alignment" {
    var layer = [_]u8{ 'm', 'u', 's', 'i', 'c' };
    var parameter = [_]u8{ 'g', 'a', 'i', 'n' };
    const pairs = [_]struct { attack: []const u8, release: []const u8, a: u64, r: u64 }{
        .{ .attack = "0", .release = "0", .a = 0, .r = 0 },
        .{ .attack = "1", .release = "257", .a = 1, .r = 257 },
        .{ .attack = "000003", .release = "524289", .a = 3, .r = 524289 },
        .{ .attack = "4294967296", .release = "18446744073709551615", .a = 4294967296, .r = std.math.maxInt(u64) },
        .{ .attack = "18446744073709551615", .release = "4294967297", .a = std.math.maxInt(u64), .r = 4294967297 },
    };
    for (pairs) |pair| {
        const parsed = parseOptions(&.{ "--layer-gain-binding-frames", &layer, &parameter, pair.attack, pair.release });
        try t.expect(parsed.failure == null);
        try t.expectEqual(@as(usize, 1), parsed.preview_layer_gain_binding_count);
        const binding = parsed.preview_layer_gain_bindings[0];
        try t.expect(binding.layer.ptr == layer[0..].ptr);
        try t.expect(binding.parameter.ptr == parameter[0..].ptr);
        try t.expectEqual(@as(usize, 9), binding.argument_index);
        try t.expectEqual(pair.a, binding.attack_frames);
        try t.expectEqual(pair.r, binding.release_frames);
        try t.expectEqual(.accepted_only, parsed.preview_parameter_sampling);
    }
}

test "legacy and explicit zero bindings preserve defaults and mix with sampling and requests" {
    const parsed = parseOptions(&.{ "--layer-gain-binding", "music", "gain", "--parameter-sampling", "observed-control-v1", "--layer-gain-binding-frames", "drums", "gain", "0", "0", "--parameter-at", "0", "gain", "0.5" });
    try t.expect(parsed.failure == null);
    try t.expectEqual(@as(usize, 2), parsed.preview_layer_gain_binding_count);
    for (parsed.preview_layer_gain_bindings[0..2]) |binding| {
        try t.expectEqual(@as(u64, 0), binding.attack_frames);
        try t.expectEqual(@as(u64, 0), binding.release_frames);
    }
    try t.expectEqual(.observed_control_v1, parsed.preview_parameter_sampling);
    try t.expectEqual(@as(usize, 1), parsed.preview_request_count);
    const defaults = arguments.parse(&.{ "preview", ".", "--into", "fresh", "--frames", "2048" });
    try t.expect(defaults.failure == null);
    try t.expectEqual(.compatibility, defaults.preview_runtime);
    try t.expectEqual(.accepted_only, defaults.preview_parameter_sampling);
    try t.expectEqual(@as(usize, 0), defaults.preview_layer_gain_binding_count);
}

test "binding frames require exactly four values and identify bad duration tokens" {
    const complete = [_][]const u8{ "--layer-gain-binding-frames", "music", "gain", "1", "2" };
    for (1..complete.len) |length| try expectFailure(parseOptions(complete[0..length]), .invalid_arguments, .missing, 9);
    try expectFailure(parseOptions(&.{ "--layer-gain-binding-frames", "", "gain", "1", "2" }), .invalid_arguments, .empty, 10);
    try expectFailure(parseOptions(&.{ "--layer-gain-binding-frames", "music", "", "1", "2" }), .invalid_arguments, .empty, 11);
    for ([_][]const u8{ "", "-1", "-0", "+1", "1.0", "1e3", "0x10", "1_000", " 1", "1 ", "NaN", "inf", "18446744073709551616", "99999999999999999999999999", "--render-only" }) |bad| {
        try expectFailure(parseOptions(&.{ "--layer-gain-binding-frames", "music", "gain", bad, "2" }), .invalid_arguments, .invalid_value, 12);
        try expectFailure(parseOptions(&.{ "--layer-gain-binding-frames", "music", "gain", "1", bad }), .invalid_arguments, .invalid_value, 13);
    }
    try expectFailure(parseOptions(&.{ "--layer-gain-binding-frames", "music", "gain", "1", "2", "3" }), .invalid_arguments, .extra, 14);
    // A duration-shaped extra token must not extend the legacy option's arity.
    try expectFailure(parseOptions(&.{ "--layer-gain-binding", "music", "gain", "1", "2" }), .invalid_arguments, .extra, 12);
}

test "binding forms share duplicate layer rejection in either order" {
    try expectFailure(parseOptions(&.{ "--layer-gain-binding", "music", "gain", "--layer-gain-binding-frames", "music", "other", "1", "2" }), .invalid_arguments, .duplicate, 12);
    try expectFailure(parseOptions(&.{ "--layer-gain-binding-frames", "music", "gain", "1", "2", "--layer-gain-binding", "music", "other" }), .invalid_arguments, .duplicate, 14);
    try expectFailure(parseOptions(&.{ "--layer-gain-binding-frames", "music", "gain", "1", "2", "--layer-gain-binding-frames", "music", "gain", "3", "4" }), .invalid_arguments, .duplicate, 14);
}

test "binding frames require explicit V1 render only and complete output options" {
    const binding = [_][]const u8{ "--layer-gain-binding-frames", "music", "gain", "1", "2" };
    for ([_][]const []const u8{
        &.{ "preview", ".", "--into", "fresh", "--frames", "2048" },
        &.{ "preview", ".", "--render-only", "--into", "fresh", "--frames", "2048" },
        &.{ "preview", ".", "--runtime", "compatibility", "--render-only", "--into", "fresh", "--frames", "2048" },
        &.{ "preview", ".", "--runtime", "v1", "--into", "fresh", "--frames", "2048" },
    }) |prefix| {
        var argv: [20][]const u8 = undefined;
        @memcpy(argv[0..prefix.len], prefix);
        @memcpy(argv[prefix.len..][0..binding.len], &binding);
        try expectFailure(arguments.parse(argv[0 .. prefix.len + binding.len]), .invalid_arguments, .unsupported_target, null);
    }
    try expectFailure(arguments.parse(&.{ "preview", ".", "--runtime", "v1", "--render-only", "--layer-gain-binding-frames", "music", "gain", "1", "2" }), .invalid_arguments, .missing, null);
    for ([_][]const u8{ "new", "validate", "import", "build", "inspect", "migrate" }) |command| {
        try expectFailure(arguments.parse(&.{ command, "project", "--layer-gain-binding-frames", "music", "gain", "1", "2" }), .invalid_arguments, .unknown, 2);
    }
    const first = arguments.parse(&.{ "preview", ".", "--layer-gain-binding-frames", "music", "gain", "1", "2", "--runtime", "v1", "--render-only", "--into", "fresh", "--frames", "2048" });
    try t.expect(first.failure == null);
}

test "diagnostic pre-scan respects all four owned binding tokens" {
    const prefix = [_][]const u8{ "--diagnostics-json", "owned.json" } ++ basic;
    var argv: [arguments.max_tokens][]const u8 = undefined;
    @memcpy(argv[0..prefix.len], &prefix);
    const at = prefix.len;
    @memcpy(argv[at..][0..5], &[_][]const u8{ "--layer-gain-binding-frames", "--diagnostics-json", "--diagnostics-json", "1", "2" });
    const parsed = arguments.parse(argv[0 .. at + 5]);
    try t.expect(parsed.failure == null);
    try t.expectEqualStrings("owned.json", parsed.report.?);
    try t.expectEqualStrings("--diagnostics-json", parsed.preview_layer_gain_bindings[0].layer);
    try t.expectEqualStrings("--diagnostics-json", parsed.preview_layer_gain_bindings[0].parameter);
    for ([_]usize{ 3, 4 }) |offset| {
        const saved = argv[at + offset];
        argv[at + offset] = "--diagnostics-json";
        const bad = arguments.parse(argv[0 .. at + 5]);
        try expectFailure(bad, .invalid_arguments, .invalid_value, at + offset);
        try t.expectEqualStrings("owned.json", bad.report.?);
        argv[at + offset] = saved;
    }
    argv[at + 5] = "--diagnostics-json";
    argv[at + 6] = "other.json";
    const duplicate = arguments.parse(argv[0 .. at + 7]);
    try expectFailure(duplicate, .invalid_arguments, .duplicate, at + 5);
    try t.expect(duplicate.report == null);
    const ids = parseOptions(&.{ "--layer-gain-binding-frames", "--parameter-sampling", "--layer-gain-binding-frames", "1", "2" });
    try t.expect(ids.failure == null);
    try t.expectEqualStrings("--parameter-sampling", ids.preview_layer_gain_bindings[0].layer);
    try t.expectEqualStrings("--layer-gain-binding-frames", ids.preview_layer_gain_bindings[0].parameter);
}

test "mixed bindings retain seven binding capacity and global token budget" {
    var argv: [arguments.max_tokens + 1][]const u8 = undefined;
    @memcpy(argv[0..basic.len], &basic);
    @memcpy(argv[9..14], &[_][]const u8{ "--layer-gain-binding-frames", "one", "gain", "1", "2" });
    for ([_][]const u8{ "two", "three", "four", "five", "six", "seven" }, 0..) |layer, index| {
        const at = 14 + index * 3;
        @memcpy(argv[at..][0..3], &[_][]const u8{ "--layer-gain-binding", layer, "gain" });
    }
    const exact = arguments.parse(argv[0..32]);
    try t.expect(exact.failure == null);
    try t.expectEqual(@as(usize, 7), exact.preview_layer_gain_binding_count);
    argv[32] = "extra";
    try expectFailure(arguments.parse(&argv), .argument_limit, .extra, null);
    // Omit final runtime flags to reach the shared capacity guard before the
    // post-parse mode gate, without exceeding the global token budget.
    argv[0] = "preview";
    argv[1] = ".";
    for ([_][]const u8{ "one", "two", "three", "four", "five", "six", "seven" }, 0..) |layer, index| {
        const at = 2 + index * 3;
        @memcpy(argv[at..][0..3], &[_][]const u8{ "--layer-gain-binding", layer, "gain" });
    }
    @memcpy(argv[23..28], &[_][]const u8{ "--layer-gain-binding-frames", "eight", "gain", "1", "2" });
    try expectFailure(arguments.parse(argv[0..28]), .argument_limit, .extra, 23);
}

test "CLI help documents frame binding grammar and unsigned domain" {
    try t.expect(std.mem.indexOf(u8, cli.help, "--layer-gain-binding-frames LAYER PARAMETER ATTACK_FRAMES RELEASE_FRAMES") != null);
    try t.expect(std.mem.indexOf(u8, cli.help, "18446744073709551615") != null);
    try t.expect(std.mem.indexOf(u8, cli.help, "no quantum alignment") != null);
    try t.expect(std.mem.indexOf(u8, cli.help, "binding ramps remain zero") == null);
}

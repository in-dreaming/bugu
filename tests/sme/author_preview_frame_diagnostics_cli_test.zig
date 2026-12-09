//! Genuine frame-range refusals through parsing, authored media, runtime,
//! human output and the on-disk diagnostics report. No injected failures.
const std = @import("std");
const cli = @import("sme-authoring-cli");
const preview = @import("sme-author-preview-v1");
const fixture = @import("sme-author-preview-parameter-fixture");
const a = std.testing.allocator;
const io = std.testing.io;
const max_frames = "18446744073709551615";
const guidance = "The preview request exceeds a safe runtime frame range. Check binding frame durations and request timing; reduce the requested range. No preview bundle was published.";

const Invocation = struct {
    result: cli.diagnostics.Result,
    stdout: std.Io.Writer.Allocating,
    stderr: std.Io.Writer.Allocating,
    fn deinit(self: *Invocation) void {
        self.stdout.deinit();
        self.stderr.deinit();
    }
};
fn invoke(dir: std.Io.Dir, attack: []const u8, release: []const u8, observed: bool) Invocation {
    return invokeFrames(dir, attack, release, observed, "2560");
}
fn invokeFrames(dir: std.Io.Dir, attack: []const u8, release: []const u8, observed: bool, frames: []const u8) Invocation {
    const case = fixture.cases[0];
    var stdout: std.Io.Writer.Allocating = .init(a);
    var stderr: std.Io.Writer.Allocating = .init(a);
    const result = cli.run(a, io, dir, &.{
        "--diagnostics-json",          "report.json", "preview",      ".",    "--runtime",      "v1",                   "--render-only",                                          "--into",         "fresh", "--frames",     frames,
        "--layer-gain-binding-frames", case.layer,    case.parameter, attack, release,          "--parameter-sampling", if (observed) "observed-control-v1" else "accepted-only", "--parameter-at", "768",   case.parameter, "0.25",
        "--parameter-at",              "1536",        case.parameter, "0.75", "--parameter-at", "2304",                 case.parameter,                                           "0.5",
    }, &stdout.writer, &stderr.writer, .{});
    return .{ .result = result, .stdout = stdout, .stderr = stderr };
}
fn setup(dir: std.Io.Dir, observed: bool) !void {
    try fixture.setup(a, io, dir, fixture.cases[0]);
    if (observed) {
        const old = try dir.readFileAlloc(io, "project.toml", a, .limited(64 * 1024));
        defer a.free(old);
        const changed = try std.mem.replaceOwned(u8, a, old, "initial=1\n", "initial=1\nattack_frames=512\nrelease_frames=512\n");
        defer a.free(changed);
        try std.testing.expect(!std.mem.eql(u8, old, changed));
        try dir.writeFile(io, .{ .sub_path = "project.toml", .data = changed });
    }
}
fn report(dir: std.Io.Dir) !std.json.Parsed(std.json.Value) {
    const bytes = try dir.readFileAlloc(io, "report.json", a, .limited(64 * 1024));
    defer a.free(bytes);
    return std.json.parseFromSlice(std.json.Value, a, bytes, .{ .allocate = .alloc_always });
}
fn contains(text: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, text, needle) != null);
}
fn clean(result: cli.diagnostics.Result) !void {
    try std.testing.expect(result.preview_failure.retained_session == null);
    try std.testing.expect(result.preview_v1_failure.retained_session == null);
    try std.testing.expect(result.preview_v1_failure.cleanup_error == null);
    try std.testing.expect(result.preview_v1_failure.cleanup_phase == null);
}
fn absent(dir: std.Io.Dir) !void {
    try std.testing.expectError(error.FileNotFound, dir.statFile(io, "fresh", .{ .follow_symlinks = false }));
}

test "real frame-range rejection has actionable human and unchanged structured diagnostics in both sampling modes" {
    for ([_]bool{ false, true }) |observed| {
        for ([_]bool{ false, true }) |attack_overflow| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try setup(tmp.dir, observed);
            var call = invoke(tmp.dir, if (attack_overflow) max_frames else "32", if (attack_overflow) "64" else max_frames, observed);
            defer call.deinit();
            const result = call.result;
            // Accepted sampling admits the changed value immediately. With
            // 512-frame authored smoothing, acceptance initially sees the old
            // value. Internal observed updates do not mint host tickets; the
            // next host request exposes the failed endpoint as a real refusal.
            // Ingress starts at 1; bank-load tickets have a separate sequence.
            const rejected_id: u64 = if (observed) (if (attack_overflow) 4 else 3) else (if (attack_overflow) 3 else 2);
            if (result.exit_code != 6 or result.preview_v1_failure.rejected_request_id != rejected_id) {
                std.debug.print("frame diagnostics observed={} attack={} exit={d} request={?d} ticket={?d} stderr={s}\n", .{ observed, attack_overflow, result.exit_code, result.preview_v1_failure.rejected_request_id, result.preview_v1_failure.rejected_ticket_id, call.stderr.written() });
            }
            try std.testing.expectEqual(@as(u8, 6), result.exit_code);
            try clean(result);
            try std.testing.expectEqualStrings("preview.V1UnsafeFrameRange", result.primary.?.code);
            try std.testing.expectEqualStrings("preview.v1.UnsafeFrameRange", result.primary.?.message_key);
            const failure = result.preview_v1_failure;
            try std.testing.expectEqual(preview.Stage.capture, failure.stage);
            try std.testing.expectEqual(error.UnsafeFrameRange, failure.first_error.?);
            try std.testing.expect(failure.first_provider_error == null and failure.load_failure == null);
            try std.testing.expectEqual(preview.music.MusicRuntimeFailureV1.resource_limit, failure.rejected_reason.?);
            try std.testing.expectEqual(rejected_id, failure.rejected_request_id.?);
            try std.testing.expectEqual(rejected_id, failure.rejected_ticket_id.?);
            try std.testing.expectEqual(@as(usize, 0), result.output_count);
            try std.testing.expectEqualStrings("", call.stdout.written());
            try absent(tmp.dir);
            const human = call.stderr.written();
            try contains(human, "preview.V1UnsafeFrameRange: ");
            try contains(human, guidance);
            try contains(human, "stage=capture");
            try contains(human, "first_error=UnsafeFrameRange");
            try contains(human, "rejected_reason=resource_limit");
            try contains(human, "cleanup_pending=false");
            var id_buffer: [80]u8 = undefined;
            try contains(human, try std.fmt.bufPrint(&id_buffer, "rejected_request_id={d}", .{rejected_id}));
            try contains(human, try std.fmt.bufPrint(&id_buffer, "rejected_ticket_id={d}", .{rejected_id}));
            try std.testing.expect(std.mem.indexOf(u8, human, "author.PreviewV1Rendered") == null);
            try std.testing.expect(std.mem.indexOf(u8, human, "internal.UnexpectedFailure") == null);

            var parsed = try report(tmp.dir);
            defer parsed.deinit();
            const root = parsed.value.object;
            try std.testing.expectEqual(@as(i64, 1), root.get("schema_version").?.integer);
            try std.testing.expect(!root.get("success").?.bool);
            try std.testing.expectEqual(@as(usize, 0), root.get("outputs").?.array.items.len);
            const diagnostics = root.get("diagnostics").?.array.items;
            try std.testing.expectEqual(@as(usize, 1), diagnostics.len);
            const diagnostic = diagnostics[0].object;
            try std.testing.expectEqualStrings("preview.V1UnsafeFrameRange", diagnostic.get("code").?.string);
            try std.testing.expectEqualStrings("preview.v1.UnsafeFrameRange", diagnostic.get("message_key").?.string);
            const args = diagnostic.get("args").?.object;
            // This is the existing V1 status schema, with no invented fields.
            try std.testing.expectEqual(@as(usize, 16), args.count());
            try std.testing.expectEqualStrings("v1_integrated_stereo_render_only", args.get("scope").?.string);
            try std.testing.expectEqualStrings("capture", args.get("stage").?.string);
            try std.testing.expectEqualStrings("UnsafeFrameRange", args.get("first_error").?.string);
            try std.testing.expectEqualStrings("resource_limit", args.get("rejected_reason").?.string);
            try std.testing.expectEqual(@as(i64, @intCast(rejected_id)), args.get("rejected_request_id").?.integer);
            try std.testing.expectEqual(@as(i64, @intCast(rejected_id)), args.get("rejected_ticket_id").?.integer);
            inline for (.{ "cleanup_pending", "complete_recording", "fresh_owner_replay_verified" }) |field| try std.testing.expect(!args.get(field).?.bool);
            inline for (.{ "first_provider_error", "load_failure", "cleanup_error", "cleanup_phase", "operation" }) |field| try std.testing.expect(args.get(field).? == .null);
            try std.testing.expectEqualStrings("preview_bundle", args.get("role").?.string);
            const publication = args.get("publication").?.object;
            try std.testing.expect(!publication.get("container_retained").?.bool);
            try std.testing.expect(!publication.get("payload_published").?.bool);
            try std.testing.expectEqualStrings("none", publication.get("container_location").?.string);
            try std.testing.expectEqualStrings("not_needed", publication.get("payload_cleanup").?.string);
            try std.testing.expect(publication.get("container_mode_at_acquisition").? == .null);
            try std.testing.expectEqualDeep(result.primary.?.args.preview_v1_status.publication, result.preview_publication);
        }
    }
}

test "valid asymmetric frame ramps still publish with authored observed smoothing and accepted sampling" {
    for ([_]bool{ false, true }) |observed| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try setup(tmp.dir, observed);
        var call = invoke(tmp.dir, "32", "64", observed);
        defer call.deinit();
        if (call.result.exit_code != 0) std.debug.print("valid diagnostic preview observed={} exit={d} stderr={s}\n", .{ observed, call.result.exit_code, call.stderr.written() });
        try std.testing.expectEqual(@as(u8, 0), call.result.exit_code);
        try clean(call.result);
        try std.testing.expectEqualStrings("author.PreviewV1Rendered", call.result.primary.?.code);
        try std.testing.expectEqual(@as(usize, 1), call.result.output_count);
        const manifest = try tmp.dir.readFileAlloc(io, "fresh/manifest.json", a, .limited(64 * 1024));
        defer a.free(manifest);
        try std.testing.expectEqualSlices(u8, manifest, call.stdout.written());
        inline for (.{ "bank.smebank", "preview.wav", "observations.json" }) |name| _ = try tmp.dir.statFile(io, "fresh/" ++ name, .{});
        var parsed = try report(tmp.dir);
        defer parsed.deinit();
        try std.testing.expect(parsed.value.object.get("success").?.bool);
        try std.testing.expectEqual(@as(usize, 1), parsed.value.object.get("outputs").?.array.items.len);
        try std.testing.expect(std.mem.indexOf(u8, call.stderr.written(), "UnsafeFrameRange") == null);
    }
}

test "malformed u64 durations remain usage errors before project IO" {
    for ([_][]const u8{ "-1", "1.5", "18446744073709551616" }) |invalid| {
        for ([_]bool{ false, true }) |attack_invalid| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            // Deliberately no project: malformed integers cannot reach capture.
            var call = invoke(tmp.dir, if (attack_invalid) invalid else "32", if (attack_invalid) "64" else invalid, false);
            defer call.deinit();
            try std.testing.expectEqual(@as(u8, 2), call.result.exit_code);
            try clean(call.result);
            try std.testing.expectEqualStrings("cli.InvalidArguments", call.result.primary.?.code);
            try std.testing.expect(call.result.preview_v1_failure.first_error == null);
            try std.testing.expectEqualStrings("", call.stdout.written());
            try std.testing.expectEqual(@as(usize, 0), call.result.output_count);
            try absent(tmp.dir);
            try std.testing.expect(std.mem.indexOf(u8, call.stderr.written(), "UnsafeFrameRange") == null);
            var parsed = try report(tmp.dir);
            defer parsed.deinit();
            try std.testing.expect(!parsed.value.object.get("success").?.bool);
            try std.testing.expectEqualStrings("cli.InvalidArguments", parsed.value.object.get("diagnostics").?.array.items[0].object.get("code").?.string);
        }
    }
}

// Preserve the original overlong fixture result rather than treating a
// diagnostic-only change as a repair of the source-clock lifetime boundary.
test "original 3072 frame fixture retains its actual InvalidTempo refusal" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try setup(tmp.dir, false);
    var call = invokeFrames(tmp.dir, "32", "64", false, "3072");
    defer call.deinit();
    try std.testing.expectEqual(@as(u8, 3), call.result.exit_code);
    try std.testing.expectEqualStrings("preview.V1InvalidTempo", call.result.primary.?.code);
    try std.testing.expectEqual(error.InvalidTempo, call.result.preview_v1_failure.first_error.?);
    try clean(call.result);
    try absent(tmp.dir);
    try std.testing.expect(!cli.diagnostics.isUnsafeFrameRequestRejection(error.InvalidTempo, call.result.preview_v1_failure));
}

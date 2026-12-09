//! Diagnostic-only coverage: no runtime, media, DSP, or session ownership.
const std = @import("std");
const cli = @import("sme-authoring-cli");
const preview = @import("sme-author-preview-v1");
const diagnostics = cli.diagnostics;
const a = std.testing.allocator;

fn rejection() preview.Failure {
    return .{
        .stage = .capture,
        .first_error = error.UnsafeFrameRange,
        .rejected_request_id = 37,
        .rejected_ticket_id = 91,
        .rejected_reason = .resource_limit,
    };
}

// An aligned, non-null opaque token only. Never dereference it, retry cleanup,
// or call a session method: these tests exercise pointer-presence guards only.
fn sessionToken() *preview.Session {
    return @ptrFromInt(@alignOf(preview.Session));
}

fn contains(text: []const u8, needle: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, text, needle) != null);
}

fn resultFor(err: anyerror, failure: preview.Failure) diagnostics.Result {
    return .{ .command = .preview, .exit_code = 6, .primary = diagnostics.previewV1Failure(err, failure), .preview_v1_failure = failure };
}

test "frame diagnostics classify only a fully attributed clean capture rejection" {
    const Mutation = enum {
        none,
        wrong_error,
        unknown_error,
        out_of_memory,
        absent_first_error,
        wrong_first_error,
        unknown_first_error,
        oom_first_error,
        wrong_stage,
        absent_reason,
        wrong_reason,
        absent_request,
        absent_ticket,
        provider_error,
        load_failure,
        retained_session,
        cleanup_error,
        cleanup_phase,
    };
    inline for (@typeInfo(Mutation).@"enum".fields) |field| {
        const mutation: Mutation = @enumFromInt(field.value);
        var failure = rejection();
        var err: anyerror = error.UnsafeFrameRange;
        switch (mutation) {
            .none => {},
            .wrong_error => err = error.RequestRejected,
            .unknown_error => err = error.PrivateUnknownFrameDiagnosticMarker,
            .out_of_memory => err = error.OutOfMemory,
            .absent_first_error => failure.first_error = null,
            .wrong_first_error => failure.first_error = error.RequestRejected,
            .unknown_first_error => failure.first_error = error.PrivateUnknownFrameDiagnosticMarker,
            .oom_first_error => failure.first_error = error.OutOfMemory,
            .wrong_stage => failure.stage = .shutdown,
            .absent_reason => failure.rejected_reason = null,
            .wrong_reason => failure.rejected_reason = .invalid_state,
            .absent_request => failure.rejected_request_id = null,
            .absent_ticket => failure.rejected_ticket_id = null,
            .provider_error => failure.first_provider_error = error.SourceReadFailed,
            .load_failure => failure.load_failure = .resource_limit,
            .retained_session => failure.retained_session = sessionToken(),
            .cleanup_error => failure.cleanup_error = error.DrainPending,
            .cleanup_phase => failure.cleanup_phase = .shutdown,
        }
        const expected = mutation == .none;
        try std.testing.expectEqual(expected, diagnostics.isUnsafeFrameRequestRejection(err, failure));
        const diagnostic = diagnostics.previewV1Failure(err, failure);
        try std.testing.expectEqual(expected, std.mem.eql(u8, "preview.V1UnsafeFrameRange", diagnostic.code));
        if (expected) {
            try std.testing.expectEqualStrings("preview.v1.UnsafeFrameRange", diagnostic.message_key);
        } else if (mutation == .out_of_memory) {
            try std.testing.expectEqualStrings("internal.OutOfMemory", diagnostic.code);
        } else if (mutation == .wrong_error) {
            try std.testing.expectEqualStrings("preview.V1RequestRejected", diagnostic.code);
        } else {
            try std.testing.expectEqualStrings("internal.UnexpectedFailure", diagnostic.code);
        }
    }
    // Each non-capture stage independently remains outside this classification.
    inline for (@typeInfo(preview.Stage).@"enum".fields) |field| {
        const stage: preview.Stage = @enumFromInt(field.value);
        var failure = rejection();
        failure.stage = stage;
        try std.testing.expectEqual(stage == .capture, diagnostics.isUnsafeFrameRequestRejection(error.UnsafeFrameRange, failure));
    }
}

test "frame diagnostics human and JSON preserve the same typed rejection facts" {
    const result = resultFor(error.UnsafeFrameRange, rejection());
    var human: std.Io.Writer.Allocating = .init(a);
    defer human.deinit();
    try diagnostics.renderHuman(&result, &human.writer);
    const text = human.written();
    for ([_][]const u8{
        "preview.V1UnsafeFrameRange",   "stage=capture",                  "rejected_request_id=37",
        "rejected_ticket_id=91",        "rejected_reason=resource_limit", "cleanup_pending=false",
        "first_error=UnsafeFrameRange",
    }) |needle| try contains(text, needle);
    // Guidance must describe the safe frame range without guessing which ramp
    // caused rejection; this diagnostic also applies to other frame endpoints.
    try std.testing.expect(std.mem.indexOf(u8, result.primary.?.message, "attack") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.primary.?.message, "release") == null);
    try contains(result.primary.?.message, "frame");

    var buffer: [8192]u8 = undefined;
    const json = try diagnostics.renderJson(&result, &buffer);
    var parsed = try std.json.parseFromSlice(std.json.Value, a, json, .{});
    defer parsed.deinit();
    const diagnostic = parsed.value.object.get("diagnostics").?.array.items[0].object;
    try std.testing.expectEqualStrings(result.primary.?.code, diagnostic.get("code").?.string);
    try std.testing.expectEqualStrings(result.primary.?.message_key, diagnostic.get("message_key").?.string);
    const args = diagnostic.get("args").?.object;
    try std.testing.expectEqualStrings("capture", args.get("stage").?.string);
    try std.testing.expectEqualStrings("UnsafeFrameRange", args.get("first_error").?.string);
    try std.testing.expectEqualStrings("resource_limit", args.get("rejected_reason").?.string);
    try std.testing.expectEqual(@as(i64, 37), args.get("rejected_request_id").?.integer);
    try std.testing.expectEqual(@as(i64, 91), args.get("rejected_ticket_id").?.integer);
    try std.testing.expect(!args.get("cleanup_pending").?.bool);
    try std.testing.expect(args.get("cleanup_error").? == .null);
    try std.testing.expect(args.get("cleanup_phase").? == .null);
    try std.testing.expect(args.get("first_provider_error").? == .null);
    try std.testing.expect(args.get("load_failure").? == .null);
    try std.testing.expectEqualStrings("v1_integrated_stereo_render_only", args.get("scope").?.string);
    try std.testing.expect(!args.get("complete_recording").?.bool);
    try std.testing.expect(!args.get("fresh_owner_replay_verified").?.bool);
    try std.testing.expectEqual(@as(usize, 16), args.count());
}

test "frame diagnostics human error names are bounded while existing JSON args remain unchanged" {
    for ([_]anyerror{ error.UnsafeFrameRange, error.OutOfMemory, error.RequestRejected, error.SourceReadFailed, error.PrivateUnknownFrameDiagnosticMarker }) |err| {
        var failure = rejection();
        failure.first_error = err;
        failure.cleanup_error = err;
        failure.cleanup_phase = .provider_release;
        failure.retained_session = sessionToken();
        const result = resultFor(err, failure);
        try std.testing.expect(!std.mem.eql(u8, "preview.V1UnsafeFrameRange", result.primary.?.code));
        var human: std.Io.Writer.Allocating = .init(a);
        defer human.deinit();
        try diagnostics.renderHuman(&result, &human.writer);
        const text = human.written();
        try contains(text, "cleanup_pending=true");
        try std.testing.expect(std.mem.indexOf(u8, text, "PrivateUnknownFrameDiagnosticMarker") == null);
        if (err != error.PrivateUnknownFrameDiagnosticMarker) {
            const first = try std.fmt.allocPrint(a, "first_error={s}", .{@errorName(err)});
            defer a.free(first);
            const cleanup = try std.fmt.allocPrint(a, "cleanup_error={s}", .{@errorName(err)});
            defer a.free(cleanup);
            try contains(text, first);
            try contains(text, cleanup);
        }
        var buffer: [8192]u8 = undefined;
        const json = try diagnostics.renderJson(&result, &buffer);
        var parsed = try std.json.parseFromSlice(std.json.Value, a, json, .{});
        defer parsed.deinit();
        const args = parsed.value.object.get("diagnostics").?.array.items[0].object.get("args").?.object;
        // JSON is the pre-existing machine interface, including error names.
        try std.testing.expectEqualStrings(@errorName(err), args.get("first_error").?.string);
        try std.testing.expectEqualStrings(@errorName(err), args.get("cleanup_error").?.string);
        try std.testing.expectEqualStrings("provider_release", args.get("cleanup_phase").?.string);
        try std.testing.expect(args.get("cleanup_pending").?.bool);
    }
}

test "frame diagnostics preserve cleanup classification even with unsafe original failure" {
    var failure = rejection();
    failure.cleanup_error = error.DrainPending;
    failure.cleanup_phase = .shutdown;
    failure.retained_session = sessionToken();
    const diagnostic = diagnostics.previewV1Failure(error.DrainPending, failure);
    try std.testing.expect(!diagnostics.isUnsafeFrameRequestRejection(error.DrainPending, failure));
    try std.testing.expectEqualStrings("preview.V1DrainPending", diagnostic.code);
    try std.testing.expectEqualStrings("preview.v1.DrainPending", diagnostic.message_key);
    try std.testing.expectEqual(error.UnsafeFrameRange, diagnostic.args.preview_v1_status.first_error.?);
    try std.testing.expectEqual(error.DrainPending, diagnostic.args.preview_v1_status.cleanup_error.?);
    try std.testing.expect(diagnostic.args.preview_v1_status.cleanup_pending);
}

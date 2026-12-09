//! Tests subprocess transport only, not a semantic replay acceptance claim.
const std = @import("std");
const p = @import("sme-debug-semantic-process");
const options = @import("options");
const t = std.testing;
const expected: p.Expected = .{ .mode = .replay, .executable_sha256 = @splat(7) };
fn report() p.Report {
    return .{ .schema_version = 1, .executable_sha256 = @splat(7), .mode = .replay, .admission = .joint_service_reads, .pacing = .notified_v1, .wire_version = 6, .verdict = .replayed, .cleanup = .joined_destroyed, .failure = .none };
}
test "strict semantic report admission rejects stale incomplete inconsistent and unknown fields" {
    var bytes: [p.max_report_bytes]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    try std.json.Stringify.value(report(), .{}, &writer);
    try t.expectEqual(.replayed, (try p.parseReport(writer.buffered(), expected, 0)).verdict);
    try t.expectError(error.InvalidReport, p.parseReport(writer.buffered(), expected, 1));
    var stale = expected;
    stale.executable_sha256[0] = 9;
    try t.expectError(error.StaleIdentity, p.parseReport(writer.buffered(), stale, 0));
    try t.expectError(error.UnexpectedEndOfInput, p.parseReport("{", expected, 0));
    var oversize: [p.max_report_bytes + 1]u8 = @splat(' ');
    try t.expectError(error.InvalidReportLength, p.parseReport(&oversize, expected, 0));
    const unknown = try std.fmt.allocPrint(t.allocator, "{s},\"unknown\":1}}", .{writer.buffered()[0 .. writer.buffered().len - 1]});
    defer t.allocator.free(unknown);
    try t.expectError(error.UnknownField, p.parseReport(unknown, expected, 0));
}
fn finish(s: *p.Supervisor) !p.Outcome {
    const start = std.Io.Clock.awake.now(t.io);
    while (s.poll() == null) {
        if (start.durationTo(std.Io.Clock.awake.now(t.io)).nanoseconds > 5 * std.time.ns_per_s) return error.TestSupervisorDidNotComplete;
        try std.Io.sleep(t.io, .fromMilliseconds(5), .awake);
    }
    const first = s.poll().?;
    try t.expectEqualDeep(first, s.poll().?);
    try t.expect(s.thread == null);
    try t.expect(first.process_reaped);
    return first;
}
test "actual fixture child success nonzero stale malformed partial and oversized output" {
    const cases = [_]struct { mode: []const u8, state: @FieldType(p.Outcome, "state") }{
        .{ .mode = "success", .state = .complete },
        .{ .mode = "nonzero", .state = .invalid_report },
        .{ .mode = "stale", .state = .invalid_report },
        .{ .mode = "malformed", .state = .invalid_report },
        .{ .mode = "partial", .state = .invalid_report },
        .{ .mode = "oversize", .state = .process_failure },
    };
    for (cases) |case| {
        const s = try p.Supervisor.startFixture(t.allocator, t.io, &.{ options.fixture_path, case.mode }, expected, 2000);
        defer s.destroy() catch unreachable;
        const result = try finish(s);
        try t.expectEqual(case.state, result.state);
        if (case.state == .complete) try t.expectEqual(.replayed, result.report.?.verdict) else try t.expect(result.report == null);
    }
}
test "timeout cancel and closed-pipe hang retain custody until actual worker and child exit" {
    for ([_][]const u8{ "hang", "closed_hang" }) |mode| {
        const s = try p.Supervisor.startFixture(t.allocator, t.io, &.{ options.fixture_path, mode }, expected, 100);
        try t.expectError(error.CleanupPending, s.destroy());
        try t.expectEqual(.timed_out, (try finish(s)).state);
        try s.destroy();
    }
    const s = try p.Supervisor.startFixture(t.allocator, t.io, &.{ options.fixture_path, "hang" }, expected, 2000);
    try t.expectError(error.CleanupPending, s.destroy());
    s.cancel();
    const result = try finish(s);
    try t.expectEqual(.canceled, result.state);
    try t.expect(result.report == null);
    try s.destroy();
}

// Real child is retained; injected OS failure is an explicit test-only seam,
// not fabricated terminal success. Removing the fault retries actual kill/wait.
test "terminate and wait errors preserve actual child custody and reject destruction" {
    for ([_]p.FixtureFault{ .terminate, .wait }) |fault| {
        const s = try p.Supervisor.startFixtureWithFault(t.allocator, t.io, &.{ options.fixture_path, "hang" }, expected, 2000, fault);
        while (!s.child_started.load(.acquire)) {
            if (s.poll() != null) return error.FixtureDidNotSpawn;
            try std.Io.sleep(t.io, .fromMilliseconds(1), .awake);
        }
        const pending = s.cancelAndJoin();
        try t.expectEqual(.cleanup_pending, pending.state);
        try t.expect(!pending.process_reaped);
        try t.expect(s.child != null and s.child.?.id != null);
        try t.expectError(error.CleanupPending, s.destroy());
        s.clearFixtureFault();
        try s.retryCleanup();
        try t.expectEqual(.canceled, (try finish(s)).state);
        try t.expect(s.child == null);
        try s.destroy();
    }
}

test "real CLI wrapper rejects missing bank before execution with typed unknown cleanup" {
    var bytes: [p.max_report_bytes]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    const ok = try p.runChild(t.allocator, t.io, &.{ "record", "--admission", "joint_service_reads", "--pacing", "notified_v1" }, &writer);
    try t.expect(!ok);
    const parsed = try std.json.parseFromSlice(p.Report, t.allocator, writer.buffered(), .{ .ignore_unknown_fields = false });
    defer parsed.deinit();
    try t.expectEqual(.failed, parsed.value.verdict);
    try t.expectEqual(.unknown, parsed.value.cleanup);
    try t.expectEqual(.execution, parsed.value.failure);
    try t.expectEqual(.record, parsed.value.mode);
    try t.expect(!std.mem.allEqual(u8, &parsed.value.executable_sha256, 0));
}

test "cleanup retry preserves actual timeout instead of inventing user cancellation" {
    const s = try p.Supervisor.startFixtureWithFault(t.allocator, t.io, &.{ options.fixture_path, "hang" }, expected, 100, .wait);
    while (s.poll() == null) try std.Io.sleep(t.io, .fromMilliseconds(5), .awake);
    try t.expectEqual(.cleanup_pending, s.poll().?.state);
    try t.expectEqual(.timed_out, s.original_outcome.?.state);
    try t.expectError(error.CleanupPending, s.destroy());
    s.cancel(); // A later user exit during retained cleanup does not rewrite cause.
    s.clearFixtureFault();
    try s.retryCleanup();
    const result = try finish(s);
    try t.expectEqual(.timed_out, result.state);
    try t.expect(result.report == null);
    try s.destroy();
}

//! Actual host reported-completion enqueue failures only. No payload/ordinal ledger,
//! Counter, producer samples, fake epochs, or overall qualification.
const std = @import("std");
const rt = @import("bugu_audio").runtime;
const Reading = rt.HostCompletionLossV1;
pub const schema_version: u32 = 1;
pub const Verdict = enum { not_observed, no_observed_host_loss, observed_host_loss, invalid };
pub const InvalidReason = enum { source_exhausted, loss_regression, exhaustion_regression, observer_count_overflow };
pub const Report = struct {
    schema: u32 = schema_version,
    source: enum { host_reported_completion_enqueue_failures } = .host_reported_completion_enqueue_failures,
    unit: enum { dropped_records } = .dropped_records,
    range: enum { control_lifetime_cumulative_at_control_guard } = .control_lifetime_cumulative_at_control_guard,
    identity_kind: enum { borrowed_control_lifetime } = .borrowed_control_lifetime,
    /// Unauthenticated external label. Totals may predate this host-labelled run.
    host_run_label: ?u64,
    /// Successful observer calls, never completion activity/producer samples.
    capture_count: u64 = 0,
    dropped_records: u64 = 0,
    exhausted: bool = false,
    first_invalid_reason: ?InvalidReason = null,
    verdict: Verdict = .not_observed,
    overall_release: enum { not_qualified } = .not_qualified,
    replay_qualification: enum { not_established } = .not_established,
};
pub const Capture = struct { reading: Reading, report: Report };
const Ledger = struct {
    value: Report,
    fn init(label: ?u64) Ledger {
        return .{ .value = .{ .host_run_label = label } };
    }
    fn invalidate(self: *Ledger, reason: InvalidReason) void {
        if (self.value.first_invalid_reason == null) self.value.first_invalid_reason = reason;
    }
    // Private synthetic-testable algorithm, not a public evidence ingress.
    fn accept(self: *Ledger, actual: Reading) void {
        if (actual.exhausted) self.invalidate(.source_exhausted);
        if (actual.dropped_records < self.value.dropped_records) self.invalidate(.loss_regression);
        if (self.value.exhausted and !actual.exhausted) self.invalidate(.exhaustion_regression);
        self.value.capture_count = std.math.add(u64, self.value.capture_count, 1) catch block: {
            self.invalidate(.observer_count_overflow);
            break :block std.math.maxInt(u64);
        };
        self.value.dropped_records = @max(self.value.dropped_records, actual.dropped_records);
        self.value.exhausted = self.value.exhausted or actual.exhausted;
        self.value.verdict = if (self.value.first_invalid_reason != null) .invalid else if (self.value.dropped_records != 0) .observed_host_loss else .no_observed_host_loss;
    }
};
/// Borrows one continuously allocated ControlRuntime; no free, reinit, ABA or
/// address-reuse protection. Host must stop producers before logical destroy
/// and all collector callers before freeing/reinitializing Control storage.
/// No reset/rebind; no pointer serialized. Count only failed host enqueue, not
/// records deliberately polled/discarded during destroy or unpolled delivery.
/// No payload/delivery conservation follows. Do not confuse these dropped host
/// records with Render enqueue retries, audio execution/lifecycle or receipt loss.
/// Previous reports are historical after any failed capture; propagate failure.
/// Cleanup itself may fail more host enqueues. A pre-destroy capture does not
/// cover cleanup: the host must retain valid Control storage through the final
/// guarded read after successful destroy, before freeing/reinitializing storage.
/// That read still does not certify delivery of records removed by destroy.
pub const Collector = struct {
    control: *rt.ControlRuntime,
    ledger: Ledger,
    pub fn init(control: *rt.ControlRuntime, host_run_label: ?u64) Collector {
        return .{ .control = control, .ledger = Ledger.init(host_run_label) };
    }
    pub fn capture(self: *Collector, control: *rt.ControlRuntime) !Capture {
        if (control != self.control) return error.ForeignControl;
        const actual = try control.readHostCompletionLossV1();
        // Source errors leave ledger unchanged. All successful readings return
        // raw evidence, even on exhausted/regressing metadata or local overflow.
        self.ledger.accept(actual);
        return .{ .reading = actual, .report = self.report() };
    }
    pub fn report(self: *const Collector) Report {
        return self.ledger.value;
    }
};

test "synthetic completion metadata initial and fresh zero are not PASS or producer samples" {
    var l = Ledger.init(null);
    try std.testing.expectEqual(.not_observed, l.value.verdict);
    l.accept(.{ .dropped_records = 0, .exhausted = false });
    try std.testing.expectEqual(.no_observed_host_loss, l.value.verdict);
    try std.testing.expectEqual(@as(u64, 1), l.value.capture_count);
    try std.testing.expectEqual(.not_qualified, l.value.overall_release);
}
test "synthetic completion metadata accepts preexisting loss and keeps repeated loss" {
    var l = Ledger.init(42);
    l.accept(.{ .dropped_records = 4, .exhausted = false });
    l.accept(.{ .dropped_records = 4, .exhausted = false });
    try std.testing.expectEqual(.observed_host_loss, l.value.verdict);
    try std.testing.expectEqual(@as(u64, 4), l.value.dropped_records);
    try std.testing.expectEqual(@as(u64, 2), l.value.capture_count);
}
test "synthetic completion loss regression is sticky and never clears maximum" {
    var l = Ledger.init(null);
    l.accept(.{ .dropped_records = 4, .exhausted = false });
    l.accept(.{ .dropped_records = 0, .exhausted = false });
    try std.testing.expectEqual(.invalid, l.value.verdict);
    try std.testing.expectEqual(InvalidReason.loss_regression, l.value.first_invalid_reason.?);
    try std.testing.expectEqual(@as(u64, 4), l.value.dropped_records);
    l.accept(.{ .dropped_records = 5, .exhausted = true });
    try std.testing.expectEqual(InvalidReason.loss_regression, l.value.first_invalid_reason.?);
    try std.testing.expectEqual(.invalid, l.value.verdict);
}
test "synthetic completion source exhaustion is invalid even zero and regression stays exhausted" {
    var l = Ledger.init(null);
    l.accept(.{ .dropped_records = 0, .exhausted = true });
    try std.testing.expectEqual(.invalid, l.value.verdict);
    try std.testing.expectEqual(InvalidReason.source_exhausted, l.value.first_invalid_reason.?);
    l.accept(.{ .dropped_records = 0, .exhausted = false });
    try std.testing.expect(l.value.exhausted);
    try std.testing.expectEqual(InvalidReason.source_exhausted, l.value.first_invalid_reason.?);
    // Explicit injected private boundary isolates the regression guard.
    var regression = Ledger.init(null);
    regression.value.exhausted = true;
    regression.accept(.{ .dropped_records = 0, .exhausted = false });
    try std.testing.expectEqual(InvalidReason.exhaustion_regression, regression.value.first_invalid_reason.?);
}
test "synthetic completion max loss is preserved and observer arithmetic exhaustion is invalid" {
    var l = Ledger.init(null);
    l.accept(.{ .dropped_records = std.math.maxInt(u64), .exhausted = false });
    try std.testing.expectEqual(.observed_host_loss, l.value.verdict);
    l.value.capture_count = std.math.maxInt(u64);
    l.accept(.{ .dropped_records = std.math.maxInt(u64), .exhausted = false });
    try std.testing.expectEqual(.invalid, l.value.verdict);
    try std.testing.expectEqual(InvalidReason.observer_count_overflow, l.value.first_invalid_reason.?);
    try std.testing.expectEqual(std.math.maxInt(u64), l.value.capture_count);
    try std.testing.expectEqual(std.math.maxInt(u64), l.value.dropped_records);
}

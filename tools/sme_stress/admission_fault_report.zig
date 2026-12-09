//! Finite source-bound fault facts, never nominal telemetry or authenticated evidence.
const std = @import("std");
pub const marker = "SME_ADMISSION_FAULT_REPORT_V1 ";
pub const max_report_bytes = 4096;
pub const CaseId = enum { retained_receipt_capacity, normal_and_emergency_admission, accepted_journal_retention };
pub const Cleanup = struct {
    live_instances: ?u64 = null,
    snapshot_pins: ?u64 = null,
    render_pins: ?u64 = null,
    fn complete(self: Cleanup) bool {
        return self.live_instances == 0 and self.snapshot_pins == 0 and self.render_pins == 0;
    }
};
pub const Capacity = struct {
    prepared: ?u64 = null,
    submitted: ?u64 = null,
    refused: ?u64 = null,
    validated_receipts: ?u64 = null,
    released: ?u64 = null,
    legacy_overflow: ?u64 = null,
    legacy_receipt_backpressure: ?u64 = null,
    legacy_blocks_high_water: ?u64 = null,
    legacy_commands_high_water: ?u64 = null,
    cleanup: Cleanup = .{},
};
pub const Emergency = struct {
    normal_accepted: ?u64 = null,
    normal_refused: ?u64 = null,
    emergency_refused: ?u64 = null,
    accepted_intents: ?u64 = null,
    cancelled: ?u64 = null,
    too_late: ?u64 = null,
    released: ?u64 = null,
    cleanup: Cleanup = .{},
};
pub const Journal = struct {
    accepted_plays: ?u64 = null,
    blocked_drained: ?u64 = null,
    retained_sequence_before: ?u64 = null,
    retained_sequence_after: ?u64 = null,
    retained_owner_references: ?u64 = null,
    drain_pending_errors: ?u64 = null,
    validated_completions: ?u64 = null,
    final_owner_references: ?u64 = null,
    cleanup: Cleanup = .{},
};
pub const Evidence = union(CaseId) {
    retained_receipt_capacity: Capacity,
    normal_and_emergency_admission: Emergency,
    accepted_journal_retention: Journal,
};
pub const Report = struct {
    schema_version: u32 = 1,
    case_id: CaseId,
    fault_case: enum { invalid, expected_degraded, retained_and_drained },
    scope: enum { source_bound_test_case } = .source_bound_test_case,
    source_binding: enum { external_run_manifest_required } = .external_run_manifest_required,
    nominal_qualification: enum { not_established } = .not_established,
    overall_release: enum { blocked } = .blocked,
    refusal_unit: enum { refused_admission_attempts } = .refused_admission_attempts,
    receipt_unit: enum { actual_validated_receipts } = .actual_validated_receipts,
    release_unit: enum { actual_successful_releases } = .actual_successful_releases,
    evidence: Evidence,
};
pub fn reduce(evidence: Evidence) Report {
    const valid = switch (evidence) {
        .retained_receipt_capacity => |v| v.prepared == 64 and v.submitted == 64 and v.refused == 2 and v.validated_receipts == 2048 and v.released == 64 and v.legacy_overflow == 2 and v.legacy_receipt_backpressure == 2 and v.legacy_blocks_high_water == 64 and v.legacy_commands_high_water == 2048 and v.cleanup.complete(),
        .normal_and_emergency_admission => |v| v.normal_accepted == 3968 and v.normal_refused == 1 and v.emergency_refused == 1 and v.accepted_intents == 32 and v.cancelled == 1 and v.too_late == 31 and v.released == 1 and v.cleanup.complete(),
        .accepted_journal_retention => |v| v.accepted_plays == 1 and v.blocked_drained == 0 and v.retained_sequence_before != null and v.retained_sequence_before == v.retained_sequence_after and v.retained_owner_references != null and v.retained_owner_references.? > 0 and v.drain_pending_errors == 1 and v.validated_completions == 1 and v.final_owner_references == 0 and v.cleanup.complete(),
    };
    return .{ .case_id = std.meta.activeTag(evidence), .fault_case = if (!valid) .invalid else if (evidence == .accepted_journal_retention) .retained_and_drained else .expected_degraded, .evidence = evidence };
}
/// Verifies this finite intentional fault classification, never nominal qualification.
pub fn requireExpectedCase(report: Report) !void {
    const expected = reduce(report.evidence);
    if (!std.meta.eql(report, expected) or expected.fault_case == .invalid) return error.InvalidFaultEvidence;
}
pub fn writeJson(writer: *std.Io.Writer, report: Report) !void {
    // Encode fully before writing marker, preventing a short buffer from emitting a partial record.
    var bytes: [max_report_bytes]u8 = undefined;
    var buffer = std.Io.Writer.fixed(&bytes);
    try std.json.Stringify.value(report, .{}, &buffer);
    try writer.writeAll(marker);
    try writer.writeAll(buffer.buffered());
    try writer.writeByte('\n');
}

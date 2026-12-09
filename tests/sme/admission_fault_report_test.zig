//! Synthetic reducer inputs, not real runtime measurements or execution proof.
const std = @import("std");
const r = @import("sme-admission-fault-report");
const t = std.testing;
fn clean() r.Cleanup {
    return .{ .live_instances = 0, .snapshot_pins = 0, .render_pins = 0 };
}
fn capacity() r.Capacity {
    return .{ .prepared = 64, .submitted = 64, .refused = 2, .validated_receipts = 2048, .released = 64, .legacy_overflow = 2, .legacy_receipt_backpressure = 2, .legacy_blocks_high_water = 64, .legacy_commands_high_water = 2048, .cleanup = clean() };
}
fn emergency() r.Emergency {
    return .{ .normal_accepted = 3968, .normal_refused = 1, .emergency_refused = 1, .accepted_intents = 32, .cancelled = 1, .too_late = 31, .released = 1, .cleanup = clean() };
}
fn journal() r.Journal {
    return .{ .accepted_plays = 1, .blocked_drained = 0, .retained_sequence_before = 4000, .retained_sequence_after = 4000, .retained_owner_references = 1, .drain_pending_errors = 1, .validated_completions = 1, .final_owner_references = 0, .cleanup = clean() };
}
test "synthetic missing admission facts never qualify" {
    const cases = [_]r.Evidence{ .{ .retained_receipt_capacity = .{} }, .{ .normal_and_emergency_admission = .{} }, .{ .accepted_journal_retention = .{} } };
    for (cases) |facts| {
        const report = r.reduce(facts);
        try t.expectEqual(.invalid, report.fault_case);
        try t.expectError(error.InvalidFaultEvidence, r.requireExpectedCase(report));
        try t.expectEqual(.blocked, report.overall_release);
    }
}
test "synthetic expected faults remain unbound and nominal unqualified" {
    const cases = [_]r.Evidence{ .{ .retained_receipt_capacity = capacity() }, .{ .normal_and_emergency_admission = emergency() }, .{ .accepted_journal_retention = journal() } };
    for (cases) |facts| {
        const report = r.reduce(facts);
        try r.requireExpectedCase(report);
        try t.expectEqual(.external_run_manifest_required, report.source_binding);
        try t.expectEqual(.not_established, report.nominal_qualification);
        try t.expectEqual(.blocked, report.overall_release);
    }
    try t.expectEqual(.retained_and_drained, r.reduce(cases[2]).fault_case);
    try t.expectEqual(.expected_degraded, r.reduce(cases[0]).fault_case);
}
test "synthetic receipt omission and wrong capacity are invalid not lost work classification" {
    var v = capacity();
    v.validated_receipts = 2047;
    try t.expectEqual(.invalid, r.reduce(.{ .retained_receipt_capacity = v }).fault_case);
    v = capacity();
    v.released = 63;
    try t.expectEqual(.invalid, r.reduce(.{ .retained_receipt_capacity = v }).fault_case);
    var e = emergency();
    e.normal_accepted = 1024;
    try t.expectEqual(.invalid, r.reduce(.{ .normal_and_emergency_admission = e }).fault_case);
    e = emergency();
    e.cancelled = 2;
    e.too_late = 30;
    try t.expectEqual(.invalid, r.reduce(.{ .normal_and_emergency_admission = e }).fault_case);
}
test "synthetic incomplete cleanup and broken retention are invalid" {
    var v = capacity();
    v.cleanup.render_pins = 1;
    try t.expectEqual(.invalid, r.reduce(.{ .retained_receipt_capacity = v }).fault_case);
    v = capacity();
    v.cleanup.live_instances = null;
    try t.expectEqual(.invalid, r.reduce(.{ .retained_receipt_capacity = v }).fault_case);
    var j = journal();
    j.retained_sequence_after = 4001;
    try t.expectEqual(.invalid, r.reduce(.{ .accepted_journal_retention = j }).fault_case);
    j = journal();
    j.retained_owner_references = 0;
    try t.expectEqual(.invalid, r.reduce(.{ .accepted_journal_retention = j }).fault_case);
    j = journal();
    j.final_owner_references = 1;
    try t.expectEqual(.invalid, r.reduce(.{ .accepted_journal_retention = j }).fault_case);
}
test "synthetic forged report tag and outcome cannot override facts" {
    var report = r.reduce(.{ .retained_receipt_capacity = capacity() });
    report.case_id = .accepted_journal_retention;
    try t.expectError(error.InvalidFaultEvidence, r.requireExpectedCase(report));
    report = r.reduce(.{ .retained_receipt_capacity = capacity() });
    report.fault_case = .retained_and_drained;
    try t.expectError(error.InvalidFaultEvidence, r.requireExpectedCase(report));
}
test "synthetic JSON marker preserves finite scope and cannot declare nominal PASS" {
    const report = r.reduce(.{ .retained_receipt_capacity = capacity() });
    var bytes: [r.max_report_bytes + r.marker.len + 1]u8 = undefined;
    var output = std.Io.Writer.fixed(&bytes);
    try r.writeJson(&output, report);
    const actual = output.buffered();
    try t.expect(std.mem.startsWith(u8, actual, r.marker));
    try t.expectEqual(@as(u8, '\n'), actual[actual.len - 1]);
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, actual, r.marker));
    for ([_][]const u8{ "retained_receipt_capacity", "expected_degraded", "external_run_manifest_required", "not_established", "blocked", "refused_admission_attempts", "actual_validated_receipts" }) |word| try t.expect(std.mem.indexOf(u8, actual, word) != null);
    for ([_][]const u8{ "reset_epoch", "sample_count", "\"PASS\"", "lost_commands", "cleanup_verified" }) |word| try t.expect(std.mem.indexOf(u8, actual, word) == null);
}

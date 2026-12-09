const std = @import("std");
const trace_coverage = @import("sme-trace-coverage");
const coverage = @import("sme-stress-coverage");
test "trace coverage includes private synthetic negative metadata checks" {
    std.testing.refAllDecls(trace_coverage);
}
test "actual trace mapping is typed and Counter evidence cannot substitute" {
    const t = std.testing;
    try t.expectEqual(@as(u32, 4), coverage.schema_version);
    const entry = coverage.entry(.trace_overflow);
    try t.expectEqual(.runtime_retained_trace, entry.producer);
    try t.expectEqual(.runtime_trace_prefix, entry.evidence_kind);
    try t.expectEqual(.borrowed_owner_lifetime, entry.identity_kind);
    // Synthetic Counter negative control; NOT actual trace-source evidence.
    const observation: coverage.Observation = .{ .metric = .trace_overflow, .run_id = 1, .reading = .{ .value = 0, .sample_count = 1, .high_water = 0, .reset_epoch = 7, .support = .valid, .overflowed = false }, .fault_fixture_qualified = true };
    const evidence: coverage.RunEvidence = .{ .run_id = 1, .expected_counter_epoch = 7, .generated_frames = 300, .submitted_frames = 256, .pending_frames = 44, .flushed_frames = 0, .accounting_coherent = true, .trace_complete = true, .all_capabilities_activated = true, .production_baseline_qualified = true, .profiling_cost_qualified = true, .rt_audit_qualified = true };
    try t.expectError(error.WrongEvidenceKind, coverage.requireOffline(evidence, &.{observation}, 300));
}
test "typed trace report serializes explicit nonqualification and no owner pointer" {
    // Synthetic report serialization only, no claim of actual captured evidence.
    const report: trace_coverage.Report = .{ .host_run_label = 5 };
    const bytes = try std.json.Stringify.valueAlloc(std.testing.allocator, report, .{});
    defer std.testing.allocator.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "not_qualified") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "not_established") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "not_observed") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "sample_count") == null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"owner\"") == null);
}

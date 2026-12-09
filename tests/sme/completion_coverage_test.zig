const std = @import("std");
const completion = @import("sme-completion-coverage");
const coverage = @import("sme-stress-coverage");
test "host completion loss has typed mapping and Counter cannot stand in" {
    const t = std.testing;
    try t.expectEqual(@as(u32, 4), coverage.schema_version);
    const entry = coverage.entry(.completion_overflow);
    try t.expectEqual(.runtime_host_completion_loss, entry.producer);
    try t.expectEqual(.runtime_host_completion_loss_snapshot, entry.evidence_kind);
    try t.expectEqual(.borrowed_control_lifetime, entry.identity_kind);
    try t.expectEqual(.events, entry.unit);
    // Synthetic Counter only: a negative control, not host loss evidence.
    const observation: coverage.Observation = .{ .metric = .completion_overflow, .run_id = 1, .reading = .{ .value = 0, .sample_count = 1, .high_water = 0, .reset_epoch = 7, .support = .valid, .overflowed = false }, .fault_fixture_qualified = true };
    const evidence: coverage.RunEvidence = .{ .run_id = 1, .expected_counter_epoch = 7, .generated_frames = 300, .submitted_frames = 256, .pending_frames = 44, .flushed_frames = 0, .accounting_coherent = true, .trace_complete = true, .all_capabilities_activated = true, .production_baseline_qualified = true, .profiling_cost_qualified = true, .rt_audit_qualified = true };
    try t.expectError(error.WrongEvidenceKind, coverage.requireOffline(evidence, &.{observation}, 300));
}
test "host completion mapping preserves trace duration accounting and unresolved command kinds" {
    const t = std.testing;
    try t.expectEqual(.runtime_trace_prefix, coverage.entry(.trace_overflow).evidence_kind);
    try t.expectEqual(.borrowed_owner_lifetime, coverage.entry(.trace_overflow).identity_kind);
    try t.expectEqual(.immutable_profile_prefix, coverage.entry(.render_duration).evidence_kind);
    try t.expectEqual(.runtime_accounting_snapshot, coverage.entry(.rendered_frames).evidence_kind);
    try t.expectEqual(.missing, coverage.entry(.command_overflow).producer);
}
test "synthetic host completion report JSON states narrow scope and no qualification" {
    const report: completion.Report = .{ .host_run_label = 1 };
    const bytes = try std.json.Stringify.valueAlloc(std.testing.allocator, report, .{});
    defer std.testing.allocator.free(bytes);
    for ([_][]const u8{ "host_reported_completion_enqueue_failures", "dropped_records", "control_lifetime_cumulative_at_control_guard", "not_observed", "not_qualified", "not_established" }) |word| {
        try std.testing.expect(std.mem.indexOf(u8, bytes, word) != null);
    }
    for ([_][]const u8{ "sample_count", "reset_epoch", "\"control\"" }) |word| {
        try std.testing.expect(std.mem.indexOf(u8, bytes, word) == null);
    }
}

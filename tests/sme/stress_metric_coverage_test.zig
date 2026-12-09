const std = @import("std");
const c = @import("sme-stress-coverage");
const t = std.testing;
fn evidence() c.RunEvidence {
    return .{ .run_id = 1, .expected_counter_epoch = 7, .generated_frames = 300, .submitted_frames = 256, .pending_frames = 44, .flushed_frames = 0, .accounting_coherent = true, .trace_complete = true, .all_capabilities_activated = true, .production_baseline_qualified = true, .profiling_cost_qualified = true, .rt_audit_qualified = true };
}
fn observed() c.Observation {
    return .{ .metric = .stream_starvation, .run_id = 1, .reading = .{ .value = 0, .sample_count = 1, .high_water = 0, .reset_epoch = 7, .support = .valid, .overflowed = false }, .fault_fixture_qualified = true };
}
test "coverage remains blocked with current production gaps" {
    try t.expectEqual(@as(u32, 4), c.schema_version);
    try t.expectEqual(@as(u32, 2), c.descriptor_schema_version);
    try t.expectEqual(.events, c.entry(.stream_starvation).unit);
    try t.expectEqual(.runtime_profiling, c.entry(.planner_duration).producer);
    try t.expectEqual(.device_only, c.entry(.physical_glitch).applicability);
    try t.expectError(error.MissingMetric, c.requireOffline(evidence(), &.{}, 300));
    var o = observed();
    o.metric = .planner_duration;
    try t.expectError(error.WrongEvidenceKind, c.requireOffline(evidence(), &.{o}, 300));
}
test "duration is actual generated frames and accounting cannot overflow" {
    var e = evidence();
    try t.expectError(error.InsufficientDuration, c.requireOffline(e, &.{}, 301));
    e.submitted_frames += 1;
    try t.expectError(error.FrameConservation, c.requireOffline(e, &.{}, 300));
    e.submitted_frames = std.math.maxInt(u64);
    try t.expectError(error.FrameConservation, c.requireOffline(e, &.{}, 300));
    e = evidence();
    e.accounting_coherent = false;
    try t.expectError(error.IncoherentAccounting, c.requireOffline(e, &.{}, 300));
}
test "missing trace capabilities or prerequisites cannot pass" {
    var e = evidence();
    e.trace_complete = false;
    try t.expectError(error.IncompleteTrace, c.requireOffline(e, &.{}, 300));
    e = evidence();
    e.all_capabilities_activated = false;
    try t.expectError(error.MissingCapability, c.requireOffline(e, &.{}, 300));
    e = evidence();
    e.profiling_cost_qualified = false;
    try t.expectError(error.MissingPrerequisite, c.requireOffline(e, &.{}, 300));
}
test "unsupported invalid overflow foreign run and fault reject" {
    var o = observed();
    o.run_id = 2;
    try t.expectError(error.ForeignRun, c.requireOffline(evidence(), &.{o}, 300));
    o = observed();
    o.reading.support = .unsupported;
    try t.expectError(error.UnsupportedProducer, c.requireOffline(evidence(), &.{o}, 300));
    o = observed();
    o.reading.sample_count = 0;
    try t.expectError(error.InvalidMeasurement, c.requireOffline(evidence(), &.{o}, 300));
    o = observed();
    o.reading.overflowed = true;
    try t.expectError(error.InvalidMeasurement, c.requireOffline(evidence(), &.{o}, 300));
    o = observed();
    o.reading.value = 1;
    try t.expectError(error.ObservedFault, c.requireOffline(evidence(), &.{o}, 300));
    o = observed();
    o.fault_fixture_qualified = false;
    try t.expectError(error.MissingFaultOracle, c.requireOffline(evidence(), &.{o}, 300));
    o = observed();
    try t.expectError(error.DuplicateMetric, c.requireOffline(evidence(), &.{ o, o }, 300));
}

test "counter reset identity is independent of run id and zero observations remain valid" {
    var e = evidence();
    var o = observed();
    // run_id=1, explicitly expected counter epoch=7; zero value with one
    // synthetic validator sample passes counter validation, then overall fails
    // missing metrics. This is not production measurement evidence.
    try t.expectError(error.MissingMetric, c.requireOffline(e, &.{o}, 300));
    o.reading.reset_epoch = e.run_id;
    try t.expectError(error.WrongCounterEpoch, c.requireOffline(e, &.{o}, 300));
    o = observed();
    e.expected_counter_epoch = 0;
    try t.expectError(error.InvalidRun, c.requireOffline(e, &.{o}, 300));
}

test "accounting inventory has unbound identity and rejects counter substitution" {
    for ([_]c.Metric{ .rendered_frames, .submitted_frames, .pending_frames, .flushed_frames }) |metric| {
        try t.expectEqual(.runtime_accounting_snapshot, c.entry(metric).evidence_kind);
        try t.expectEqual(.accounting_boundary_unbound, c.entry(metric).identity_kind);
        var o = observed();
        o.metric = metric;
        // Even a mismatched epoch must not obscure the wrong evidence kind.
        o.reading.reset_epoch = 999;
        try t.expectError(error.WrongEvidenceKind, c.requireOffline(evidence(), &.{o}, 300));
    }
    try t.expectEqual(.counter_epoch, c.entry(.stream_starvation).identity_kind);
    try t.expectEqual(.immutable_profile_run, c.entry(.render_duration).identity_kind);
}

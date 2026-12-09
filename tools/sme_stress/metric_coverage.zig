//! TASK022 coverage schema, not a substitute for real producer evidence.
const std = @import("std");
const profiling = @import("sme-profiling-coverage");
const audio = @import("bugu_audio");
const p = audio.music.StressProfilingV1;
const metrics = @import("sme-trace").metrics;
pub const schema_version: u32 = 4;
pub const descriptor_schema_version = metrics.descriptor_schema_version;
pub const Metric = metrics.Metric;
pub const Applicability = enum { offline_required, device_only };
pub const Producer = enum { missing, renderer_stream_fault, runtime_accounting, device_observer, runtime_profiling, runtime_retained_trace, runtime_host_completion_loss };
pub const Entry = struct {
    metric: Metric,
    applicability: Applicability,
    producer: Producer,
    evidence_kind: enum { counter_reading, immutable_profile_prefix, runtime_accounting_snapshot, runtime_trace_prefix, runtime_host_completion_loss_snapshot },
    unit: metrics.Unit,
    identity_kind: enum { counter_epoch, immutable_profile_run, accounting_boundary_unbound, borrowed_owner_lifetime, borrowed_control_lifetime },
    overflow: metrics.OverflowBehavior = .saturates_and_invalidates,
};
/// This inventory is deliberately pessimistic: presence of a Counter or Timer
/// type is not attachment of that metric to its production owner.
/// runtime_accounting is a source locator only: actual RuntimeAccounting is
/// NOT a Counter and has no counter reset_epoch. takeAccountingBoundary reads
/// a genuine backend-local acquisition snapshot, but cross-backend/run identity
/// is still unbound; this counter-only overall API does not accept that snapshot.
/// trace_overflow here covers ONLY retained input/schedule prefix lost-record
/// events (descriptor unit events), not every trace sink or diagnostics ring.
/// Timer.trace_overflow measures timing-ring loss separately; duration coverage
/// remains independent. This retained prefix evidence is not a Counter.
/// Its borrowed owner lifetime has no reset epoch or producer sample_count;
/// the counter-only gate rejects it and prefix health is not replay PASS.
/// completion_overflow here means ONLY failed host reported-completion enqueue
/// (descriptor unit events). It excludes Render retries, execution/lifecycle and
/// receipt loss or records deliberately polled/discarded during destroy. No
/// delivery conservation follows. This snapshot is not the mixed legacy Counter.
/// Never substitute device_epoch or run_id for a missing counter reset epoch.
pub fn entry(metric: Metric) Entry {
    return .{
        .metric = metric,
        .evidence_kind = if (metric == .completion_overflow) .runtime_host_completion_loss_snapshot else if (metric == .trace_overflow) .runtime_trace_prefix else if (isDuration(metric)) .immutable_profile_prefix else if (isAccounting(metric)) .runtime_accounting_snapshot else .counter_reading,
        .identity_kind = if (metric == .completion_overflow) .borrowed_control_lifetime else if (metric == .trace_overflow) .borrowed_owner_lifetime else if (isDuration(metric)) .immutable_profile_run else if (isAccounting(metric)) .accounting_boundary_unbound else .counter_epoch,
        .unit = metrics.descriptor(metric).unit,
        .applicability = switch (metric) {
            .callback_duration, .callback_deadline_miss, .backend_reported_underrun, .physical_glitch, .delivered_observation => .device_only,
            else => .offline_required,
        },
        .producer = switch (metric) {
            .render_duration, .control_duration, .planner_duration => .runtime_profiling,
            .stream_starvation => .renderer_stream_fault,
            .trace_overflow => .runtime_retained_trace,
            .completion_overflow => .runtime_host_completion_loss,
            .rendered_frames, .submitted_frames, .pending_frames, .flushed_frames => .runtime_accounting,
            else => .missing,
        },
    };
}
pub const Observation = struct {
    metric: Metric,
    run_id: u64,
    reading: metrics.Reading,
    fault_fixture_qualified: bool,
};
pub const RunEvidence = struct {
    run_id: u64,
    /// Independently declared counter reset epoch, never inferred from run_id.
    expected_counter_epoch: u64,
    generated_frames: u64,
    submitted_frames: u64,
    pending_frames: u64,
    flushed_frames: u64,
    accounting_coherent: bool,
    trace_complete: bool,
    all_capabilities_activated: bool,
    production_baseline_qualified: bool,
    profiling_cost_qualified: bool,
    rt_audit_qualified: bool,
};
/// Checks applicable offline evidence only. Success never qualifies TASK022's
/// separate device half. Caller must supply measured, not fabricated, readings.
pub fn requireOffline(evidence: RunEvidence, observations: []const Observation, minimum_generated_frames: u64) !void {
    if (evidence.run_id == 0 or evidence.expected_counter_epoch == 0 or minimum_generated_frames == 0) return error.InvalidRun;
    if (!evidence.accounting_coherent) return error.IncoherentAccounting;
    const a = @addWithOverflow(evidence.submitted_frames, evidence.pending_frames);
    const b = @addWithOverflow(a[0], evidence.flushed_frames);
    if (a[1] != 0 or b[1] != 0 or b[0] != evidence.generated_frames) return error.FrameConservation;
    if (evidence.generated_frames < minimum_generated_frames) return error.InsufficientDuration;
    if (!evidence.trace_complete) return error.IncompleteTrace;
    if (!evidence.all_capabilities_activated) return error.MissingCapability;
    if (!evidence.production_baseline_qualified or !evidence.profiling_cost_qualified or !evidence.rt_audit_qualified) return error.MissingPrerequisite;
    var seen = [_]bool{false} ** std.meta.fields(Metric).len;
    for (observations) |observation| {
        const index = @intFromEnum(observation.metric);
        if (seen[index]) return error.DuplicateMetric;
        seen[index] = true;
        if (observation.run_id != evidence.run_id) return error.ForeignRun;
        const description = entry(observation.metric);
        if (description.evidence_kind != .counter_reading) return error.WrongEvidenceKind;
        if (observation.reading.reset_epoch != evidence.expected_counter_epoch) return error.WrongCounterEpoch;
        if (description.applicability == .device_only) continue;
        if (description.producer == .missing) return error.MissingProducer;
        try observation.reading.requireValid();
        if (!observation.fault_fixture_qualified) return error.MissingFaultOracle;
        if (observation.metric == .stream_starvation and observation.reading.value != 0) return error.ObservedFault;
    }
    inline for (std.meta.fields(Metric)) |field| {
        const metric: Metric = @enumFromInt(field.value);
        if (entry(metric).applicability == .offline_required and !seen[field.value]) return error.MissingMetric;
    }
}

fn isAccounting(metric: Metric) bool {
    return switch (metric) {
        .rendered_frames, .submitted_frames, .pending_frames, .flushed_frames => true,
        else => false,
    };
}
fn isDuration(metric: Metric) bool {
    return switch (metric) {
        .render_duration, .control_duration, .planner_duration => true,
        else => false,
    };
}
pub const DurationSource = enum { renderer_render_owned_normal, control_integrated_owner_inclusive, planner_schedule_transition_solver_calls };
pub const DurationValue = struct { source: DurationSource, measured: profiling.Aggregate };
pub const DurationSnapshot = struct {
    identity: profiling.ResetIdentity,
    range: enum { quiescent_prefix } = .quiescent_prefix,
    unit: metrics.Unit = .nanoseconds,
    render: DurationValue,
    control: DurationValue,
    planner: DurationValue,
    /// Not included in normal-render duration; may remain unobserved.
    shutdown_render: profiling.Aggregate,
    /// Next sequence per scope, the exact transferred cumulative prefix frontier.
    scope_frontiers: [3]u64,
    operations: [8]profiling.Aggregate,
};
/// Real-producer duration coverage ONLY. Caller must feed actual drained samples
/// to this ledger and supply actual quiescent readings. No struct type proves
/// provenance against a caller fabricating inputs; tests label synthetic inputs.
/// This does not enter requireOffline's overall PASS path: that API accepts
/// counter observations only and rejects durations with WrongEvidenceKind.
/// No automatic fault-oracle, cost, RT, full-duration or whole-lifetime evidence.
pub fn requireDurationPrefix(expected_identity: profiling.ResetIdentity, ledger: *profiling.ProfilingLedger, readings: [3]p.Reading, boundary: profiling.Boundary) !DurationSnapshot {
    const prefix = try ledger.sealQuiescentPrefix(expected_identity, readings, boundary);
    const normal = prefix.operations[@intFromEnum(p.Operation.render)];
    if (!normal.observed() or !prefix.scopes[1].observed() or !prefix.scopes[2].observed()) {
        ledger.invalid = true;
        return error.MissingDurationSamples;
    }
    return .{
        .identity = prefix.identity,
        .render = .{ .source = .renderer_render_owned_normal, .measured = normal },
        .control = .{ .source = .control_integrated_owner_inclusive, .measured = prefix.scopes[1] },
        .planner = .{ .source = .planner_schedule_transition_solver_calls, .measured = prefix.scopes[2] },
        .shutdown_render = prefix.operations[@intFromEnum(p.Operation.shutdown_render)],
        .scope_frontiers = .{ prefix.scopes[0].count, prefix.scopes[1].count, prefix.scopes[2].count },
        .operations = prefix.operations,
    };
}

pub const AccountingSnapshot = struct {
    /// External label only: the backend does NOT authenticate this run or its
    /// start time. Cumulative totals may predate the labelled host run.
    host_run_id: u64,
    /// Unique only within the same pinned backend lifetime; NOT a global ID.
    backend_local_serial: u64,
    source: enum { offline_boundary_acquisition } = .offline_boundary_acquisition,
    range: enum { adapter_lifetime_cumulative } = .adapter_lifetime_cumulative,
    time_semantics: enum { acquisition_cached } = .acquisition_cached,
    frame_unit: metrics.Unit = .frames,
    render_frame: u64,
    render_call_sequence: u64,
    /// device_epoch and observation_sequence remain actual data, never a
    /// counter reset identity or proof of a host-run baseline.
    accounting: audio.device.RuntimeAccounting,
    hardware_tail_known: bool,
};
/// Authenticates a currently held boundary and copies its acquisition-time
/// observation. Does NOT acquire/release or consume the token: caller must
/// release even after failure/loss. Backend, adapter and renderer must remain
/// pinned; a later loss can arrive immediately after validation. This historical
/// value has no pointer/token and is not authority to mutate/read the backend.
/// No fresh-at-validation claim, cache self-comparison proof, run-duration,
/// physical-tail, fault/cost/RT or overall coverage qualification follows.
pub fn takeAccountingBoundary(host_run_id: u64, backend: *audio.RuntimeOfflineBackend, token: audio.RuntimeOfflineBackend.BoundaryV1) !AccountingSnapshot {
    if (host_run_id == 0) return error.InvalidRun;
    const actual = try backend.validateBoundaryV1(token);
    if (actual.serial != token.serial) return error.InvalidBoundary;
    if (actual.accounting.pending_frames != 0) return error.PendingPcm;
    const disposed = @addWithOverflow(actual.accounting.submitted_frames, actual.accounting.flushed_frames);
    if (disposed[1] != 0 or disposed[0] != actual.accounting.generated_frames) return error.FrameConservation;
    return .{
        .host_run_id = host_run_id,
        .backend_local_serial = actual.serial,
        .render_frame = actual.render_frame,
        .render_call_sequence = actual.render_call_sequence,
        .accounting = actual.accounting,
        .hardware_tail_known = actual.hardware_tail_known,
    };
}

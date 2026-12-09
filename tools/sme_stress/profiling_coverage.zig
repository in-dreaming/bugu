//! Transfer ledger for actual profiling samples, not a stress qualification.
//! No clock reads, producer access, allocation, reset, or metrics.Reading coercion.
const p = @import("bugu_audio").music.StressProfilingV1;

/// Source binding audited against f72784680d24a3590e46fb981933620d70043551.
/// These are semantic source anchors, not line-number or runtime identities:
///
/// | source anchor | scope | operations |
/// | src/runtime/runtime.zig RuntimeRenderer.renderOwned | render | render (renderEntered), shutdown_render (renderShutdownQuiescent) |
/// | src/runtime/runtime.zig ControlRuntime.withMusicTickOwnedV1 | control | integrated_tick, live_tick, chronology_tick |
/// | src/music/resident_runtime.zig MusicRuntime.scheduleTransition: solver.planStart / solver.plan / solver.verifyPcm | planner | planner_start / planner_transition / planner_pcm |
///
/// Unit: elapsed nanoseconds, not clock resolution/accuracy. Each owner is
/// default-disabled; disabled or unsupported clock readings cannot qualify.
/// Identity is immutable_profile_run(run_id), NOT a resettable counter epoch.
/// Control is inclusive of nested planner work; do not sum overlapping scopes.
/// Render covers operations entering renderOwned, including its early returns;
/// admission rejected before entry is not sampled. Neither category measures
/// device callbacks. Operation buckets with no observations remain missing.
///
/// This ledger is ONLY the real-producer transfer/reconciliation prerequisite.
/// tools/sme_stress/metric_coverage.zig can seal this ledger into a typed
/// duration-only prefix snapshot; its counter-only overall gate still rejects
/// duration observations. This does not satisfy that overall gate. No automatic
/// fault-oracle, 8-hour, cost, RT, device, capability or release qualification.
pub const source_binding_commit = "f72784680d24a3590e46fb981933620d70043551";

pub const ResetIdentity = union(enum) { immutable_profile_run: u64, counter_epoch: u64 };
pub const Boundary = enum { active, producers_quiescent };
pub const Aggregate = struct {
    count: u64 = 0,
    total_nanos: u64 = 0,
    max_nanos: u64 = 0,
    pub fn observed(self: Aggregate) bool {
        return self.count != 0;
    }
    fn adding(self: Aggregate, nanos: u64) !Aggregate {
        const count = @addWithOverflow(self.count, 1);
        const sum = @addWithOverflow(self.total_nanos, nanos);
        if (count[1] != 0 or sum[1] != 0) return error.ArithmeticOverflow;
        return .{ .count = count[0], .total_nanos = sum[0], .max_nanos = @max(self.max_nanos, nanos) };
    }
};
pub const Prefix = struct {
    identity: ResetIdentity,
    scopes: [3]Aggregate,
    /// Empty buckets mean unobserved, NOT measured zero cost. Render and
    /// shutdown_render remain distinct; inclusive Control overlaps Planner.
    operations: [8]Aggregate,
};
pub const ProfilingLedger = struct {
    run_id: u64,
    scopes: [3]Aggregate = @splat(.{}),
    operations: [8]Aggregate = @splat(.{}),
    invalid: bool = false,
    sealed: bool = false,

    pub fn init(identity: ResetIdentity) !ProfilingLedger {
        return .{ .run_id = try run(identity) };
    }
    fn run(identity: ResetIdentity) !u64 {
        return switch (identity) {
            .counter_epoch => error.WrongResetKind,
            .immutable_profile_run => |id| if (id == 0) error.InvalidRun else id,
        };
    }
    fn expectedScope(operation: p.Operation) p.Scope {
        return switch (operation) {
            .render, .shutdown_render => .render,
            .integrated_tick, .live_tick, .chronology_tick => .control,
            .planner_start, .planner_transition, .planner_pcm => .planner,
        };
    }
    pub fn ingest(self: *ProfilingLedger, sample: p.Sample) !void {
        self.ingestChecked(sample) catch |err| {
            self.invalid = true;
            return err;
        };
    }
    fn ingestChecked(self: *ProfilingLedger, sample: p.Sample) !void {
        if (self.invalid) return error.InvalidLedger;
        if (self.sealed) return error.SealedLedger;
        if (sample.run_id != self.run_id) return error.ForeignRun;
        if (sample.scope != expectedScope(sample.operation)) return error.WrongScope;
        if (sample.nanos == 0) return error.InvalidDuration;
        if (sample.scope != .render and sample.frame_count != 0) return error.InvalidFrames;
        const scope = @intFromEnum(sample.scope);
        const operation = @intFromEnum(sample.operation);
        // Producer sequence starts at zero and counts every measured operation,
        // not only the normal-render subset. No gap recovery or resynchronizing.
        if (sample.sequence != self.scopes[scope].count) return error.SequenceMismatch;
        const next_scope = try self.scopes[scope].adding(sample.nanos);
        const next_operation = try self.operations[operation].adding(sample.nanos);
        self.scopes[scope] = next_scope;
        self.operations[operation] = next_operation;
    }
    /// Caller must actually exclude all producers, then drain every ring before
    /// supplying these final readings in render/control/planner order. `boundary`
    /// is a precondition assertion, not a synchronization token or OS proof.
    /// Certifies only this cumulative quiescent prefix; later shutdown/cleanup
    /// operations are NOT retrospectively included, nor is whole-run pass implied.
    pub fn sealQuiescentPrefix(self: *ProfilingLedger, identity: ResetIdentity, readings: [3]p.Reading, boundary: Boundary) !Prefix {
        return self.sealChecked(identity, readings, boundary) catch |err| {
            self.invalid = true;
            return err;
        };
    }
    fn sealChecked(self: *ProfilingLedger, identity: ResetIdentity, readings: [3]p.Reading, boundary: Boundary) !Prefix {
        if (self.invalid) return error.InvalidLedger;
        if (self.sealed) return error.SealedLedger;
        if (try run(identity) != self.run_id) return error.ForeignRun;
        if (boundary != .producers_quiescent) return error.ActiveProducers;
        for (readings, self.scopes) |reading, total| {
            if (reading.run_id != self.run_id) return error.ForeignRun;
            try reading.requireValid();
            if (reading.pending != 0) return error.UndrainedSamples;
            if (reading.samples != total.count or reading.total_nanos != total.total_nanos or reading.max_nanos != total.max_nanos) return error.AggregateMismatch;
        }
        self.sealed = true;
        return .{ .identity = identity, .scopes = self.scopes, .operations = self.operations };
    }
};

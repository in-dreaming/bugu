//! Actual retained diagnostic transfer, not replay or stress qualification.
//! No Counter conversion, snapshot mixing, allocation, reset or public ingest.
const std = @import("std");
const music = @import("bugu_audio").music;
const trace = music.trace;
const Provenance = music.MusicRetainedTraceWithProvenanceV1;
const Requirements = music.MusicHistoryRequirementsV1;
pub const schema_version: u32 = 1;
pub const Verdict = enum { not_observed, lossless_prefix, observed_loss, invalid_prefix };
pub const InvalidReason = enum { ordinal_gap_or_reset, loss_regression, provenance_invalid_or_downgraded, arithmetic_overflow };
pub const Report = struct {
    schema: u32 = schema_version,
    source: enum { runtime_retained_trace } = .runtime_retained_trace,
    scope: enum { retained_input_schedule_only } = .retained_input_schedule_only,
    loss_unit: enum { dropped_records } = .dropped_records,
    // Timing-ring/observer/sink losses are separate sources, not covered here.
    identity_kind: enum { borrowed_owner_lifetime } = .borrowed_owner_lifetime,
    range: enum { transferred_diagnostic_prefix_from_origin } = .transferred_diagnostic_prefix_from_origin,
    /// External label only, never owner authentication or counter epoch.
    host_run_label: ?u64,
    input_origin: u64 = 0,
    schedule_origin: u64 = 0,
    /// Latest returned endpoints (saturated on arithmetic failure); after
    /// invalidity these are NOT validated frontiers.
    input_next: u64 = 0,
    schedule_next: u64 = 0,
    input_records: u64 = 0,
    schedule_records: u64 = 0,
    /// Successful API transfers, including empty transfers; NOT producer samples.
    capture_count: u64 = 0,
    inputs_dropped: u64 = 0,
    schedule_dropped: u64 = 0,
    counter_exhausted: bool = false,
    requirements: ?Requirements = null,
    invalid: bool = false,
    first_invalid_reason: ?InvalidReason = null,
    verdict: Verdict = .not_observed,
    overall_release: enum { not_qualified } = .not_qualified,
    replay_qualification: enum { not_established } = .not_established,
};
pub const Capture = struct {
    /// Exact returned metadata, even when the ledger becomes invalid.
    provenance: Provenance,
    /// Copied values live in caller buffers until overwritten. Not persistence.
    inputs: []const trace.Input,
    schedule: []const trace.ScheduleEntry,
    report: Report,
};
const Ledger = struct {
    value: Report,
    fn init(label: ?u64) Ledger {
        return .{ .value = .{ .host_run_label = label } };
    }
    fn invalidate(self: *Ledger, reason: InvalidReason) void {
        self.value.invalid = true;
        if (self.value.first_invalid_reason == null) self.value.first_invalid_reason = reason;
    }
    fn add(self: *Ledger, lhs: u64, rhs: u64) u64 {
        return std.math.add(u64, lhs, rhs) catch {
            self.invalidate(.arithmetic_overflow);
            return std.math.maxInt(u64);
        };
    }
    fn count(self: *Ledger, n: usize) u64 {
        return std.math.cast(u64, n) orelse {
            self.invalidate(.arithmetic_overflow);
            return std.math.maxInt(u64);
        };
    }
    // Private metadata algorithm. Tests exercising this directly are synthetic,
    // never actual-producer evidence. Only Collector.capture uses it publicly.
    fn accept(self: *Ledger, actual: Provenance) void {
        const b = actual.batch;
        if (b.input_begin != self.value.input_next or b.schedule_begin != self.value.schedule_next) self.invalidate(.ordinal_gap_or_reset);
        const ni = self.count(b.input_count);
        const ns = self.count(b.schedule_count);
        const input_next = self.add(b.input_begin, ni);
        const schedule_next = self.add(b.schedule_begin, ns);
        const input_records = self.add(self.value.input_records, ni);
        const schedule_records = self.add(self.value.schedule_records, ns);
        const capture_count = self.add(self.value.capture_count, 1);
        if (b.inputs_dropped < self.value.inputs_dropped or b.schedule_dropped < self.value.schedule_dropped or
            (self.value.counter_exhausted and !b.counter_exhausted)) self.invalidate(.loss_regression);
        self.value.inputs_dropped = @max(self.value.inputs_dropped, b.inputs_dropped);
        self.value.schedule_dropped = @max(self.value.schedule_dropped, b.schedule_dropped);
        self.value.counter_exhausted = self.value.counter_exhausted or b.counter_exhausted;
        const r = actual.requirements;
        const valid_pair = switch (r.replay_contract) {
            .existing_contract => r.live_capture == .not_applicable,
            .live_chronology_v1 => r.live_capture == .unavailable,
        };
        if (!valid_pair) self.invalidate(.provenance_invalid_or_downgraded);
        const downgrade = if (self.value.requirements) |previous|
            previous.replay_contract == .live_chronology_v1 and r.replay_contract != .live_chronology_v1
        else
            false;
        if (downgrade) self.invalidate(.provenance_invalid_or_downgraded);
        // Preserve strongest valid requirement on malformed/downgraded input;
        // Capture.provenance still contains the exact offending raw value.
        if (valid_pair and !downgrade) self.value.requirements = r;
        self.value.input_next = input_next;
        self.value.schedule_next = schedule_next;
        self.value.input_records = input_records;
        self.value.schedule_records = schedule_records;
        self.value.capture_count = capture_count;
        self.value.verdict = if (self.value.invalid) .invalid_prefix else if (self.value.counter_exhausted or self.value.inputs_dropped != 0 or self.value.schedule_dropped != 0) .observed_loss else if (input_records != 0 or schedule_records != 0) .lossless_prefix else .not_observed;
    }
    fn requireLossless(self: *const Ledger) !Report {
        return switch (self.value.verdict) {
            .invalid_prefix => error.InvalidTracePrefix,
            .observed_loss => error.ObservedTraceLoss,
            .not_observed => error.MissingTraceSamples,
            .lossless_prefix => self.value,
        };
    }
};
/// Borrow only: host must retain this exact continuously live owner until all
/// calls finish and discard Collector before destruction. Pointer association
/// does not protect against destruction/address reuse and is never serialized.
/// Do not copy/rebind this collector to aggregate another lifetime. An earlier
/// report is historical only; a later failed capture cannot qualify a run.
pub const Collector = struct {
    owner: *music.MusicRuntime,
    ledger: Ledger,
    pub fn init(owner: *music.MusicRuntime, host_run_label: ?u64) Collector {
        return .{ .owner = owner, .ledger = Ledger.init(host_run_label) };
    }
    pub fn capture(self: *Collector, owner: *music.MusicRuntime, inputs: []trace.Input, schedule: []trace.ScheduleEntry) !Capture {
        if (owner != self.owner) return error.ForeignOwner;
        // All source errors are atomic and leave this ledger unchanged. Once
        // this succeeds, neither loss nor invalidity may hide consumed records.
        const actual = try owner.copyAndDrainTraceWithProvenanceV1(inputs, schedule);
        self.ledger.accept(actual);
        return .{ .provenance = actual, .inputs = inputs[0..actual.batch.input_count], .schedule = schedule[0..actual.batch.schedule_count], .report = self.report() };
    }
    pub fn report(self: *const Collector) Report {
        return self.ledger.value;
    }
    /// Narrow diagnostic-prefix assertion only, never overall PASS/replay.
    pub fn requireLosslessPrefix(self: *const Collector) !Report {
        return self.ledger.requireLossless();
    }
};

fn synthetic(input_begin: u64, input_count: usize, schedule_begin: u64, schedule_count: usize) Provenance {
    return .{ .batch = .{ .input_begin = input_begin, .input_count = input_count, .schedule_begin = schedule_begin, .schedule_count = schedule_count, .inputs_dropped = 0, .schedule_dropped = 0, .counter_exhausted = false }, .requirements = .{ .replay_contract = .existing_contract, .live_capture = .not_applicable } };
}
test "synthetic private ledger empty is not samples and independent channels continue" {
    var l = Ledger.init(null);
    l.accept(synthetic(0, 0, 0, 0));
    try std.testing.expectError(error.MissingTraceSamples, l.requireLossless());
    l.accept(synthetic(0, 2, 0, 0));
    l.accept(synthetic(2, 0, 0, 3));
    l.accept(synthetic(2, 0, 3, 0));
    const r = try l.requireLossless();
    try std.testing.expectEqual(@as(u64, 2), r.input_records);
    try std.testing.expectEqual(@as(u64, 3), r.schedule_records);
    try std.testing.expectEqual(@as(u64, 4), r.capture_count);
}
test "synthetic private ledger origin gaps backwards and duplicate nonempty stay invalid" {
    for ([_]Provenance{ synthetic(1, 1, 0, 0), synthetic(0, 0, 1, 1), synthetic(0, 1, 0, 0), synthetic(1, 0, 0, 0) }) |bad| {
        var l = Ledger.init(null);
        l.accept(synthetic(0, 1, 0, 1));
        l.accept(bad);
        try std.testing.expectError(error.InvalidTracePrefix, l.requireLossless());
        l.accept(synthetic(l.value.input_next, 0, l.value.schedule_next, 0));
        try std.testing.expectError(error.InvalidTracePrefix, l.requireLossless());
    }
    var origin = Ledger.init(null);
    origin.accept(synthetic(1, 0, 0, 0));
    try std.testing.expectError(error.InvalidTracePrefix, origin.requireLossless());
}
test "synthetic private ledger actual loss flags remain nonPASS through empty" {
    for (0..3) |kind| {
        var l = Ledger.init(null);
        var b = synthetic(0, 1, 0, 1);
        if (kind == 0) b.batch.inputs_dropped = 4;
        if (kind == 1) b.batch.schedule_dropped = 7;
        if (kind == 2) b.batch.counter_exhausted = true;
        l.accept(b);
        try std.testing.expectError(error.ObservedTraceLoss, l.requireLossless());
        b.batch.input_begin = 1;
        b.batch.input_count = 0;
        b.batch.schedule_begin = 1;
        b.batch.schedule_count = 0;
        l.accept(b);
        try std.testing.expectError(error.ObservedTraceLoss, l.requireLossless());
        l.accept(synthetic(1, 0, 1, 0));
        try std.testing.expectError(error.InvalidTracePrefix, l.requireLossless());
    }
}
test "synthetic private ledger provenance legal upgrade and malformed downgrade rejection" {
    var l = Ledger.init(null);
    l.accept(synthetic(0, 1, 0, 0));
    var live = synthetic(1, 0, 0, 0);
    live.requirements = .{ .replay_contract = .live_chronology_v1, .live_capture = .unavailable };
    l.accept(live);
    _ = try l.requireLossless();
    l.accept(synthetic(1, 0, 0, 0));
    try std.testing.expectError(error.InvalidTracePrefix, l.requireLossless());
    try std.testing.expectEqual(.live_chronology_v1, l.value.requirements.?.replay_contract);
    for (0..2) |kind| {
        var malformed = Ledger.init(null);
        var b = synthetic(0, 1, 0, 0);
        if (kind == 0) b.requirements.live_capture = .unavailable else b.requirements.replay_contract = .live_chronology_v1;
        malformed.accept(b);
        try std.testing.expectError(error.InvalidTracePrefix, malformed.requireLossless());
    }
}
test "synthetic private ledger arithmetic and metadata count exhaustion invalidate without rollback" {
    for (0..5) |kind| {
        var l = Ledger.init(null);
        const max = std.math.maxInt(u64);
        var b = synthetic(0, 1, 0, 1);
        switch (kind) {
            0 => {
                l.value.input_next = max;
                b.batch.input_begin = max;
            },
            1 => {
                l.value.schedule_next = max;
                b.batch.schedule_begin = max;
            },
            2 => l.value.input_records = max,
            3 => l.value.capture_count = max,
            else => l.value.schedule_records = max,
        }
        l.accept(b);
        try std.testing.expectError(error.InvalidTracePrefix, l.requireLossless());
        if (kind != 4) try std.testing.expectEqual(@as(u64, 1), l.value.schedule_records);
    }
}
test "synthetic private ledger preserves both saturated loss counters without summing" {
    var l = Ledger.init(null);
    var b = synthetic(0, 0, 0, 0);
    b.batch.inputs_dropped = std.math.maxInt(u64);
    b.batch.schedule_dropped = std.math.maxInt(u64);
    l.accept(b);
    try std.testing.expectEqual(std.math.maxInt(u64), l.value.inputs_dropped);
    try std.testing.expectEqual(std.math.maxInt(u64), l.value.schedule_dropped);
    try std.testing.expectError(error.ObservedTraceLoss, l.requireLossless());
    try std.testing.expect(!l.value.invalid);
}

test "synthetic private ledger first invalid reason is precise and sticky" {
    var gap = Ledger.init(null);
    gap.accept(synthetic(1, 0, 0, 0));
    try std.testing.expectEqual(InvalidReason.ordinal_gap_or_reset, gap.value.first_invalid_reason.?);
    gap.value.capture_count = std.math.maxInt(u64);
    gap.accept(synthetic(1, 0, 0, 0));
    try std.testing.expectEqual(InvalidReason.ordinal_gap_or_reset, gap.value.first_invalid_reason.?);
    var arithmetic = Ledger.init(null);
    arithmetic.value.capture_count = std.math.maxInt(u64);
    arithmetic.accept(synthetic(0, 0, 0, 0));
    try std.testing.expectEqual(InvalidReason.arithmetic_overflow, arithmetic.value.first_invalid_reason.?);
    var loss = Ledger.init(null);
    var b = synthetic(0, 0, 0, 0);
    b.batch.schedule_dropped = 1;
    loss.accept(b);
    loss.accept(synthetic(0, 0, 0, 0));
    try std.testing.expectEqual(InvalidReason.loss_regression, loss.value.first_invalid_reason.?);
    var provenance = Ledger.init(null);
    b.requirements.live_capture = .unavailable;
    provenance.accept(b);
    try std.testing.expectEqual(InvalidReason.provenance_invalid_or_downgraded, provenance.value.first_invalid_reason.?);
}

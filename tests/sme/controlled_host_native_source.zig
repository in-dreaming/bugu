//! Actual native values consumed by the same finite Host builder. This is an
//! in-memory private decoder interface, not a new persistent format or complete
//! Host admission. All slices borrow the immutable original captured source.
const std = @import("std");
pub const P = @import("controlled_host_plan.zig");
pub const rt = @import("bugu_audio").runtime;
pub const native = rt.capture_order;
pub const stream = rt.streaming.stream;
pub const observation = stream.observation;
pub const readiness = stream.readiness_observation;
pub const max_pairs = P.MAX_NODES / 2;
pub const max_typed = P.MAX_NODES;

/// Produced by exact native before/after matching in one genuine role lane.
/// These are checkpoint coordinates, not operation-atomic or drain-order IDs.
pub const Pair = struct {
    before: P.Coord,
    after: P.Coord,
    operation: u64,
    site: native.Site,
    index: u64,
    generation: u64,
    before_value: ?u64,
    after_value: ?u64,
};
/// Stable binding obtained from the actual initialized Service and its original
/// source/session lifecycle. Fresh establishes its own corresponding values.
/// This struct itself is not proof that the initialization/finalization occurred.
pub const ServiceIdentity = struct {
    service: u64,
    runtime_generation: u64,
    job_slots: u16,
    stream_slots: u16,
    initial_next_job: u64,
};
pub const Worker = struct { operation: u64, ordinal: u64, value: stream.WorkerFact };
pub const Supply = struct {
    operation: u64,
    ordinal: u64,
    handle: readiness.Handle,
    requested_frame: ?u64,
    begin_parent: u64,
    read: readiness.SupplyRead,
};
pub const Acceptance = struct { operation: u64, ordinal: u64, evidence: observation.Acceptance };
pub const Query = struct {
    operation: u64,
    ordinal: u64,
    key: readiness.QueryKey,
    read: readiness.QueryRead,
    /// Actual returned value is comparison/source-binding material only.
    /// Null is retained for a real error/defer with its partial reached reads.
    returned: ?@import("sme-trace").Input,
};
pub const JobInput = struct {
    identity: ServiceIdentity,
    pairs: []const Pair,
    worker: []const Worker,
    supply: []const Supply,
    acceptance: []const Acceptance,
    queries: []const Query,
};

/// These obligations are deliberately not booleans supplied by a tape. The
/// eventual same-consumer lifetime pass must bind actual initialization and a
/// final sealed Service tail before these reads obtain absent-upper discharge.
pub const TailObligation = struct { slot: u16, job: u64, read_after: P.Coord };
pub const SelectionObligation = struct { slot: u16, job: u64, operation: u64, running_before: P.Coord };
pub const JobDerivation = struct {
    /// Every initial-free read still needs the genuine Service-birth lower.
    initial_free_required: []const TailObligation,
    /// Native priority/realize_frame/job comparison still needs actual stream
    /// open/options provenance. Queued membership is not that proof.
    selection_policy_required: []const SelectionObligation,
    edges: []const P.RuleEdge,
    closed_tail_required: []const TailObligation,
    /// Every job-related scalar pair must be consumed exactly once. Other
    /// scalar sites remain outside this pass and cannot acquire coverage here.
    covered_pairs: []const bool,
    work: u64,
};

pub fn role(value: native.Role) P.Role {
    return switch (value) {
        .control => .control,
        .render => .render,
        .worker => .worker,
    };
}
pub fn sameHandle(a: readiness.Handle, b: readiness.Handle) bool {
    return a.index == b.index and a.generation == b.generation;
}

// Decoder implementation is appended in this external continuation. A native
// Host-complete plan entry is intentionally absent until every reached family,
// lifetime receipt and immutable-source binding is independently checked.
comptime {
    if (@typeInfo(native.Role).@"enum".fields.len != 3) @compileError("native role mapping changed");
}

pub const NativeInput = struct {
    /// Native C/R/W, with all begin, point and end records from the original
    /// closed producer streams. No per-operation reset or drain-order merge.
    lanes: [3][]const native.Record,
};
pub const DecodeStorage = struct {
    points: [P.MAX_NODES]P.Point,
    pairs: [max_pairs]Pair,
};
pub const Decoded = struct {
    points: []const P.Point,
    pairs: []const Pair,
    native_length: u64,
    native_digest: [32]u8,
    operations: [3]u64,
    // Hash covers ALL original scalar fields including true end result/seal.
    // It is one component of the complete corpus binding, not its replacement.
};
pub const DecodeLimits = struct {
    records: usize = P.MAX_NODES,
    pairs: usize = max_pairs,
    nesting: usize = 64,
};

/// Strict native grammar and nested endpoint matching. This does not grant
/// non-holder semantic coverage: unknown/reached sites remain in `pairs` for
/// the exact rule pass, and no complete-Host finalize entry is exported here.
pub fn decodeNative(input: NativeInput, storage: *DecodeStorage, limits: DecodeLimits) P.Error!Decoded {
    if (limits.records > P.MAX_NODES or limits.pairs > max_pairs or limits.nesting > 64) return error.Exhausted;
    var total: usize = 0;
    for (input.lanes) |lane| {
        if (lane.len > limits.records - total) return error.Exhausted;
        if (aliases(native.Record, lane, storage)) return error.Corrupt;
        total += lane.len;
    }
    var hash = NativeHash{};
    try hash.bytes("controlled-host-native-records-v1\x00");
    var operations = [_]u64{ 0, 0, 0 };
    var point_count: usize = 0;
    var pair_count: usize = 0;
    for (input.lanes, 0..) |lane, r| {
        try hash.integer(r);
        try hash.integer(lane.len);
        var active: ?u64 = null;
        var ordinal: u64 = 0;
        var first: usize = 0;
        var stack: [64]struct { record: native.Record, pair: usize } = undefined;
        var depth: usize = 0;
        for (lane, 0..) |record, i| {
            const actual_role = role(record.role);
            if (@intFromEnum(actual_role) != r or record.sequence != i + 1) return error.Corrupt;
            if (record.kind != .end and (record.point_count != 0 or record.result_code != 0)) return error.Corrupt;
            const is_point = record.kind == .point;
            if (is_point != (record.site != null)) return error.Corrupt;
            if (!is_point and (record.index != 0 or record.generation != 0 or record.value != null)) return error.Corrupt;
            switch (record.kind) {
                .begin => {
                    if (active != null or depth != 0 or record.operation != operations[r] + 1 or record.point_ordinal != 1 or record.edge != .before) return error.Corrupt;
                    operations[r] = record.operation;
                    active = record.operation;
                    first = point_count;
                },
                .point => {
                    if (active == null or record.operation != active.? or record.point_ordinal != ordinal + 1) return error.Corrupt;
                    switch (record.edge) {
                        .before => {
                            if (depth == limits.nesting) return error.Exhausted;
                            if (pair_count == limits.pairs) return error.Exhausted;
                            stack[depth] = .{ .record = record, .pair = pair_count };
                            storage.pairs[pair_count] = .{
                                .before = .{ .role = actual_role, .seq = record.sequence },
                                .after = .{ .role = actual_role, .seq = 0 },
                                .operation = record.operation,
                                .site = record.site.?,
                                .index = record.index,
                                .generation = record.generation,
                                .before_value = record.value,
                                .after_value = null,
                            };
                            pair_count += 1;
                            depth += 1;
                        },
                        .after => {
                            if (depth == 0) return error.Corrupt;
                            const entry = stack[depth - 1];
                            const before = entry.record;
                            if (before.site != record.site or before.index != record.index or before.generation != record.generation) return error.Corrupt;
                            storage.pairs[entry.pair].after.seq = record.sequence;
                            storage.pairs[entry.pair].after_value = record.value;
                            depth -= 1;
                        },
                    }
                },
                .end => {
                    if (active == null or record.operation != active.? or record.point_ordinal != ordinal + 1 or record.edge != .after or record.point_count != record.point_ordinal or depth != 0) return error.Corrupt;
                    active = null;
                    for (storage.points[first..point_count]) |*p| p.count = record.point_count;
                },
            }
            const kind: P.Kind = switch (record.kind) {
                .begin => .begin,
                .point => .checkpoint,
                .end => .end,
            };
            storage.points[point_count] = .{
                .role = actual_role,
                .seq = record.sequence,
                .operation = record.operation,
                .point = record.point_ordinal,
                .count = if (record.kind == .end) record.point_count else 0,
                .kind = kind,
                .site = if (record.site) |site| holderSite(site) else .generic,
                .edge = if (is_point) switch (record.edge) {
                    .before => .before,
                    .after => .after,
                } else .none,
                .value = record.value,
                .index = record.index,
                .generation = record.generation,
            };
            point_count += 1;
            ordinal = record.point_ordinal;
            try hash.record(record);
        }
        if (active != null or depth != 0) return error.Corrupt;
    }
    // Reserving each pair at its original before endpoint retains canonical
    // native role/sequence order, even for nested pairs, in one linear pass.
    return .{ .points = storage.points[0..point_count], .pairs = storage.pairs[0..pair_count], .native_length = hash.length, .native_digest = hash.sha.finalResult(), .operations = operations };
}
fn holderSite(site: native.Site) P.Site {
    return switch (site) {
        .service_worker_claim => .worker_claim,
        .service_worker_idle => .worker_idle,
        .service_service_prepare_claim => .service_prepare_claim,
        .service_service_prepare_idle => .service_prepare_idle,
        .service_stream_close_claim => .stream_close_claim,
        .service_stream_close_idle => .stream_close_idle,
        // A staging representation only. Native site identity is retained in
        // the Pair and original hash; this does NOT mark any family covered.
        else => .trusted_rule_endpoint,
    };
}
fn aliases(comptime T: type, values: []const T, storage: *DecodeStorage) bool {
    if (values.len == 0) return false;
    const begin = @intFromPtr(values.ptr);
    const size = std.math.mul(usize, values.len, @sizeOf(T)) catch return true;
    const end = std.math.add(usize, begin, size) catch return true;
    const target = @intFromPtr(storage);
    const target_end = std.math.add(usize, target, @sizeOf(DecodeStorage)) catch return true;
    return begin < target_end and target < end;
}
const NativeHash = struct {
    sha: std.crypto.hash.sha2.Sha256 = std.crypto.hash.sha2.Sha256.init(.{}),
    length: u64 = 0,
    fn bytes(self: *NativeHash, value: []const u8) P.Error!void {
        if (value.len > P.MAX_SOURCE_BYTES - self.length) return error.Exhausted;
        self.sha.update(value);
        self.length += value.len;
    }
    fn integer(self: *NativeHash, value: u64) P.Error!void {
        var raw: [8]u8 = undefined;
        std.mem.writeInt(u64, &raw, value, .little);
        try self.bytes(&raw);
    }
    fn record(self: *NativeHash, value: native.Record) P.Error!void {
        try self.integer(@intFromEnum(role(value.role)));
        try self.integer(value.sequence);
        try self.integer(value.operation);
        try self.integer(value.point_ordinal);
        try self.integer(switch (value.kind) {
            .begin => 1,
            .point => 2,
            .end => 3,
        });
        try self.integer(@intFromBool(value.site != null));
        try self.integer(if (value.site) |site| @intFromEnum(site) else 0);
        try self.integer(switch (value.edge) {
            .before => 0,
            .after => 1,
        });
        try self.integer(value.index);
        try self.integer(value.generation);
        try self.integer(@intFromBool(value.value != null));
        try self.integer(value.value orelse 0);
        try self.integer(value.point_count);
        try self.integer(value.result_code);
    }
};
comptime {
    const fields = std.meta.fields(native.Record);
    const names = .{ "role", "sequence", "operation", "point_ordinal", "kind", "site", "edge", "index", "generation", "value", "point_count", "result_code" };
    const types = .{ native.Role, u64, u64, u64, native.Kind, ?native.Site, native.Edge, u64, u64, ?u64, u64, u32 };
    if (fields.len != names.len) @compileError("native Record fields changed");
    for (fields, names, types) |field, name, Type| if (!std.mem.eql(u8, field.name, name) or field.type != Type) @compileError("native Record shape changed");
    if (std.meta.fields(native.Kind).len != 3 or std.meta.fields(native.Edge).len != 2) @compileError("native endpoint enums changed");
}

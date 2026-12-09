//! Original-source binding for the same finite native job/holder consumer.
//! Every admission re-decodes original native records and re-derives job edges.
//! Hashes establish consistency with the supplied source, not authenticity.
//! This is a same-build private in-memory contract, not a persistent wire codec.
const std = @import("std");
const N = @import("controlled_host_native_source.zig");
const J = @import("controlled_host_job_rules.zig");
const P = N.P;
pub const Original = struct {
    native: N.NativeInput,
    service: N.ServiceIdentity,
    worker: []const N.Worker,
    supply: []const N.Supply,
    acceptance: []const N.Acceptance,
    queries: []const N.Query,
};
pub const Storage = struct { decoded: N.DecodeStorage, jobs: J.Storage, plan: P.Storage, identity: [40]u8 };
pub const Result = struct {
    plan: P.Plan,
    native: N.Decoded,
    jobs: N.JobDerivation,
    original_length: u64,
    original_digest: [32]u8,
};
const Derived = struct { source: P.Source, native: N.Decoded, jobs: N.JobDerivation, length: u64, digest: [32]u8 };

/// Still a partial source rule plan. Uncovered pairs, source/clock/selection and
/// actual birth/tail obligations cannot be waived by this function or by EOF.
pub fn compile(original: Original, storage: *Storage) P.Error!Result {
    const derived = try derive(original, storage);
    const plan = try P.compile(derived.source, &storage.plan, .{});
    return .{ .plan = plan, .native = derived.native, .jobs = derived.jobs, .original_length = derived.length, .original_digest = derived.digest };
}
pub fn admit(original: Original, proposed: *const Result, scratch: *Storage) P.Error!Result {
    // The proposed header and every borrowed payload must survive derivation.
    if (overlap(@intFromPtr(proposed), @sizeOf(Result), @intFromPtr(scratch), @sizeOf(Storage))) return error.Corrupt;
    try rejectProposedAlias(proposed, scratch);
    const derived = try derive(original, scratch);
    if (proposed.original_length != derived.length or !std.mem.eql(u8, &proposed.original_digest, &derived.digest)) return error.Corrupt;
    const plan = try P.admit(derived.source, &proposed.plan, &scratch.plan, .{});
    if (!std.meta.eql(proposed.native.operations, derived.native.operations) or proposed.native.native_length != derived.native.native_length or !std.mem.eql(u8, &proposed.native.native_digest, &derived.native.native_digest)) return error.Corrupt;
    try sameSlice(P.Point, proposed.native.points, derived.native.points);
    try sameSlice(N.Pair, proposed.native.pairs, derived.native.pairs);
    try sameSlice(P.RuleEdge, proposed.jobs.edges, derived.jobs.edges);
    try sameSlice(N.TailObligation, proposed.jobs.initial_free_required, derived.jobs.initial_free_required);
    if (!std.meta.eql(proposed.jobs.work, derived.jobs.work) or !std.meta.eql(proposed.jobs.closed_tail_required.len, derived.jobs.closed_tail_required.len) or proposed.jobs.selection_policy_required.len != derived.jobs.selection_policy_required.len or proposed.jobs.covered_pairs.len != derived.jobs.covered_pairs.len) return error.Corrupt;
    for (proposed.jobs.closed_tail_required, derived.jobs.closed_tail_required) |a, b| if (!std.meta.eql(a, b)) return error.Corrupt;
    for (proposed.jobs.selection_policy_required, derived.jobs.selection_policy_required) |a, b| if (!std.meta.eql(a, b)) return error.Corrupt;
    if (!std.mem.eql(bool, proposed.jobs.covered_pairs, derived.jobs.covered_pairs)) return error.Corrupt;
    return .{ .plan = plan, .native = derived.native, .jobs = derived.jobs, .original_length = derived.length, .original_digest = derived.digest };
}
fn derive(original: Original, storage: *Storage) P.Error!Derived {
    // Validate all original borrows against the WHOLE scratch before decoder or
    // rule writes, not merely against the component currently being filled.
    for (original.native.lanes) |lane| if (alias(N.native.Record, lane, storage)) return error.Corrupt;
    if (alias(N.Worker, original.worker, storage) or alias(N.Supply, original.supply, storage) or alias(N.Acceptance, original.acceptance, storage) or alias(N.Query, original.queries, storage)) return error.Corrupt;
    const decoded = try N.decodeNative(original.native, &storage.decoded, .{});
    const jobs = try J.derive(.{ .identity = original.service, .pairs = decoded.pairs, .worker = original.worker, .supply = original.supply, .acceptance = original.acceptance, .queries = original.queries }, &storage.jobs, .{});
    var hash: Canonical = .{};
    try hash.bytes("controlled-host-native-job-source-v1\x00");
    try hash.value(original.service);
    try hash.value(decoded.native_length);
    try hash.value(decoded.native_digest);
    try hash.slice(N.Worker, original.worker);
    try hash.slice(N.Supply, original.supply);
    try hash.slice(N.Acceptance, original.acceptance);
    try hash.slice(N.Query, original.queries);
    const digest = hash.sha.finalResult();
    // P hashes this complete canonical-source digest/length, all native nodes,
    // and the independently reconstructed exact rule edges again. The source
    // identity bytes must be stable until P.compile/admit returns; use storage.
    const length = std.math.add(u64, hash.length, decoded.native_length) catch return error.Exhausted;
    if (length > P.MAX_SOURCE_BYTES) return error.Exhausted;
    std.mem.writeInt(u64, storage.identity[0..8], length, .little);
    storage.identity[8..].* = digest;
    return .{ .source = .{ .points = decoded.points, .edges = jobs.edges, .identity = &storage.identity }, .native = decoded, .jobs = jobs, .length = length, .digest = digest };
}
fn sameSlice(comptime T: type, a: []const T, b: []const T) P.Error!void {
    if (a.len != b.len) return error.Corrupt;
    for (a, b) |x, y| if (!std.meta.eql(x, y)) return error.Corrupt;
}
fn rejectProposedAlias(proposed: *const Result, scratch: *Storage) P.Error!void {
    if (proposed.native.points.len > P.MAX_NODES or proposed.native.pairs.len > N.max_pairs or proposed.jobs.edges.len > P.MAX_EDGES or proposed.jobs.initial_free_required.len > N.max_pairs or proposed.jobs.closed_tail_required.len > N.max_pairs or proposed.jobs.selection_policy_required.len > J.MAX_LIFETIMES or proposed.jobs.covered_pairs.len > N.max_pairs) return error.Exhausted;
    if (alias(u8, proposed.plan.rules, scratch)) return error.Corrupt;
    for (proposed.plan.lanes) |lane| if (alias(P.Point, lane, scratch)) return error.Corrupt;
    for (proposed.plan.required) |lane| if (alias([3]u64, lane, scratch)) return error.Corrupt;
    if (alias(P.Holder, proposed.plan.holders, scratch) or alias(P.Selection, proposed.plan.selected, scratch) or alias(P.Point, proposed.native.points, scratch) or alias(N.Pair, proposed.native.pairs, scratch) or alias(P.RuleEdge, proposed.jobs.edges, scratch) or alias(N.TailObligation, proposed.jobs.initial_free_required, scratch) or alias(N.TailObligation, proposed.jobs.closed_tail_required, scratch) or alias(N.SelectionObligation, proposed.jobs.selection_policy_required, scratch) or alias(bool, proposed.jobs.covered_pairs, scratch)) return error.Corrupt;
}
fn alias(comptime T: type, values: []const T, storage: *Storage) bool {
    const size = std.math.mul(usize, values.len, @sizeOf(T)) catch return true;
    return overlap(@intFromPtr(values.ptr), size, @intFromPtr(storage), @sizeOf(Storage));
}
fn overlap(a: usize, a_size: usize, b: usize, b_size: usize) bool {
    if (a_size == 0 or b_size == 0) return false;
    const ae = std.math.add(usize, a, a_size) catch return true;
    const be = std.math.add(usize, b, b_size) catch return true;
    return a < be and b < ae;
}
/// All original native fields recursively participate. Slice pointers/padding
/// are excluded; lengths and elements are retained. Local native error ordinals
/// are same-build values here, not stable wire reason codes. Pointer fields or
/// unsupported future native types fail compilation instead of disappearing.
const Canonical = struct {
    sha: std.crypto.hash.sha2.Sha256 = std.crypto.hash.sha2.Sha256.init(.{}),
    length: u64 = 0,
    fn bytes(self: *Canonical, bytes_: []const u8) P.Error!void {
        if (bytes_.len > P.MAX_SOURCE_BYTES - self.length) return error.Exhausted;
        self.sha.update(bytes_);
        self.length += bytes_.len;
    }
    fn integer(self: *Canonical, number: u64) P.Error!void {
        var bytes_: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes_, number, .little);
        try self.bytes(&bytes_);
    }
    fn slice(self: *Canonical, comptime T: type, values: []const T) P.Error!void {
        try self.integer(values.len);
        for (values) |element| try self.value(element);
    }
    fn value(self: *Canonical, v: anytype) P.Error!void {
        const T = @TypeOf(v);
        switch (@typeInfo(T)) {
            .bool => try self.integer(@intFromBool(v)),
            .int => |info| {
                if (info.bits > 64) @compileError("unsupported canonical native integer");
                if (info.signedness == .signed) {
                    const extended: i64 = v;
                    try self.integer(@bitCast(extended));
                } else try self.integer(v);
            },
            .@"enum" => try self.integer(@intFromEnum(v)),
            .optional => {
                try self.integer(@intFromBool(v != null));
                if (v) |present| try self.value(present);
            },
            .array => for (v) |element| try self.value(element),
            .@"struct" => |info| inline for (info.fields) |field| try self.value(@field(v, field.name)),
            .@"union" => |info| {
                if (info.tag_type == null) @compileError("untagged canonical native union");
                const tag = std.meta.activeTag(v);
                try self.integer(@intFromEnum(tag));
                inline for (info.fields) |field| if (tag == @field(info.tag_type.?, field.name)) {
                    try self.value(@field(v, field.name));
                    return;
                };
                unreachable;
            },
            .void => {},
            else => @compileError("unsupported canonical native field type " ++ @typeName(T)),
        }
    }
};

//! External, test-local bounded port of holder_checkpoint_model.py.
//! This proves only the holder/checkpoint algorithm subset. Other rule edges are
//! trusted TEST inputs, never tape authority. No Host-complete admission exists.
//! Source, Plan and their backing Storage must remain immutable while in use.
//! SHA-256 establishes byte consistency only, never source custody/authenticity.
const std = @import("std");
pub const cursor = @import("sme-semantic-plan-cursor");
pub const Role = cursor.Role;
pub const Kind = cursor.Kind;
pub const roles = cursor.roles; // Native C/R/W, deliberately NOT wire C/W/R.

pub const VERSION: u32 = 1;
pub const RULES = "host-holder-checkpoint-zig-subset-1";
pub const MAX_NODES = 4096; // Shared total across all three lanes.
pub const MAX_EDGES = 8192;
pub const MAX_HOLDERS = 512;
pub const MAX_FAILURES = 512;
pub const MAX_CANDIDATES = 8192;
pub const MAX_STEPS = 10_000_000;
pub const MAX_SOURCE_BYTES = 2 * 1024 * 1024;
pub const Error = error{ Corrupt, UnsupportedWitness, UnsupportedCoverage, UnsupportedSemanticFamily, Exhausted };

pub const Coverage = enum(u8) { holder_subset_test_only = 0, host_complete = 1 };
pub const Site = enum(u8) {
    generic = 0,
    worker_claim = 1,
    worker_idle = 2,
    service_prepare_claim = 3,
    service_prepare_idle = 4,
    stream_close_claim = 5,
    stream_close_idle = 6,
    /// An opaque synthetic endpoint whose non-holder edges the TEST supplies.
    /// This tag does not claim derivation of any actual Host semantic family.
    trusted_rule_endpoint = 7,
    unknown = 255,
};
pub const EdgeKind = enum(u8) { none = 0, before = 1, after = 2 };
pub const Family = enum(u8) { worker_claim = 1, service_prepare_claim = 2, stream_close_claim = 3 };
pub const Coord = struct { role: Role, seq: u64 };
pub const Point = struct {
    role: Role,
    seq: u64,
    operation: u64,
    point: u64,
    count: u64,
    kind: Kind,
    site: Site = .generic,
    edge: EdgeKind = .none,
    value: ?u64 = null,
    index: u64 = 0,
    generation: u64 = 0,

    pub fn coord(self: Point) Coord {
        return .{ .role = self.role, .seq = self.seq };
    }
};
pub const Edge = struct { source: Coord, target: Coord };
pub const RuleEdge = struct {
    source: Coord,
    target: Coord,
    /// Fixed test-rule identity. Included in source binding, not semantic proof.
    reason: u64 = 0,
};
pub const Source = struct {
    points: []const Point,
    edges: []const RuleEdge = &.{},
    identity: []const u8 = "synthetic-one-service-source-v1",
    coverage: Coverage = .holder_subset_test_only,
};
pub const Limits = struct {
    nodes: usize = MAX_NODES,
    edges: usize = MAX_EDGES,
    holders: usize = MAX_HOLDERS,
    failures: usize = MAX_FAILURES,
    candidates: usize = MAX_CANDIDATES,
    steps: u64 = MAX_STEPS,
};
pub const Metrics = struct {
    nodes: usize = 0,
    rule_edges: usize = 0,
    holders: usize = 0,
    failures: usize = 0,
    candidates: usize = 0,
    steps: u64 = 0,
    rebuilds: usize = 0,
    source_bytes: u64 = 0,
    storage_bytes: usize = @sizeOf(Storage),
};
pub const Holder = struct {
    family: Family,
    role: Role,
    claim_before: Coord,
    claim_after: Coord,
    idle_before: Coord,
    idle_after: Coord,
};
pub const Failure = struct { family: Family, role: Role, before: Coord, after: Coord };
pub const Selection = struct { failed_before: Coord, holder_claim_before: Coord };
pub const Binding = struct { length: u64, digest: [32]u8 };

/// Caller allocates this once (e.g. allocator.create); no resizing, adjacency
/// graph, external sort, recursion, or per-candidate graph copy is used.
/// Reusing or mutating it invalidates every Plan borrowing it.
pub const Storage = struct {
    points: [MAX_NODES]Point,
    required: [MAX_NODES][3]u64,
    ancestors: [MAX_NODES][3]u64,
    schedule: [MAX_NODES]Coord,
    present: [MAX_NODES]bool,
    source_order: [MAX_NODES]u16,
    holders: [MAX_HOLDERS]Holder,
    failures: [MAX_FAILURES]Failure,
    unresolved: [MAX_FAILURES]bool,
    selected: [MAX_FAILURES]Selection,
};

pub const WireNode = struct {
    role: u8,
    seq: u64,
    operation: u64,
    point: u64,
    kind: Kind,
    operation_point_count: u64,
    required: [3]u64, // Wire C/W/R, explicitly converted from native C/R/W.
};

pub fn fromWireRole(role: u8) Error!Role {
    return switch (role) {
        0 => .control,
        1 => .worker,
        2 => .render,
        else => error.Corrupt,
    };
}
pub fn toWireRole(role: Role) u8 {
    return switch (role) {
        .control => 0,
        .render => 2,
        .worker => 1,
    };
}
pub fn fromWireRequired(required: [3]u64) [3]u64 {
    return .{ required[0], required[2], required[1] };
}
pub fn toWireRequired(required: [3]u64) [3]u64 {
    return .{ required[0], required[2], required[1] };
}

pub const Plan = struct {
    version: u32 = VERSION,
    rules: []const u8 = RULES,
    coverage: Coverage = .holder_subset_test_only,
    source_length: u64,
    source_digest: [32]u8,
    lanes: [3][]const Point,
    required: [3][]const [3]u64,
    holders: []const Holder,
    selected: []const Selection,
    metrics: Metrics,

    /// This adapter is graph bookkeeping only. It neither admits a semantic plan
    /// nor attests that a native effect happened. Keep this Plan at a stable address.
    pub fn cursorSource(self: *const Plan) cursor.Source {
        return .{ .context = @ptrCast(@constCast(self)), .read = readNode };
    }
    pub fn cursorLimits(self: *const Plan) Error!cursor.Limits {
        const total = try shape(self);
        return .{
            .role_node_counts = .{ @intCast(self.lanes[0].len), @intCast(self.lanes[1].len), @intCast(self.lanes[2].len) },
            .max_nodes_per_operation = MAX_NODES,
            .max_source_reads = @as(u64, @intCast(total)) + 3,
        };
    }
    pub fn wireNode(self: *const Plan, coord: Coord) Error!WireNode {
        _ = try shape(self);
        const r = ri(coord.role);
        if (coord.seq == 0 or coord.seq > self.lanes[r].len) return error.Corrupt;
        const q: usize = @intCast(coord.seq - 1);
        const p = self.lanes[r][q];
        return .{ .role = toWireRole(p.role), .seq = p.seq, .operation = p.operation, .point = p.point, .kind = p.kind, .operation_point_count = p.count, .required = toWireRequired(self.required[r][q]) };
    }
    fn readNode(context: *anyopaque, role: Role, seq: u64) anyerror!?cursor.Node {
        const self: *const Plan = @ptrCast(@alignCast(context));
        const r = ri(role);
        if (seq == 0 or self.required[r].len != self.lanes[r].len) return error.Corrupt;
        if (seq > self.lanes[r].len) return null;
        const q: usize = @intCast(seq - 1);
        const p = self.lanes[r][q];
        return .{ .role = p.role, .seq = p.seq, .operation = p.operation, .point = p.point, .kind = p.kind, .operation_point_count = p.count, .required = self.required[r][q] };
    }
};

/// Graph-only validation, deliberately distinct from source-bound admission.
/// Simulation consumes the EXISTING cursor at point/checkpoint granularity.
pub fn preflight(plan: *const Plan) Error!cursor.Validation {
    const limits = try plan.cursorLimits();
    return cursor.preflight(plan.cursorSource(), limits) catch return error.Corrupt;
}

pub fn compile(source: Source, storage: *Storage, limits: Limits) Error!Plan {
    var builder = try Builder.init(source, storage, limits);
    return builder.finish();
}

/// Requires independently retained original source, not a source reconstructed
/// from proposed nodes. Rebuilds every lane/dependency/holder/selection. SHA is
/// consistency only. Both source and proposed storage must be disjoint from scratch.
/// Returns ONLY the freshly recomputed values, never proposed mutable state.
pub fn admit(source: Source, proposed: *const Plan, scratch: *Storage, limits: Limits) Error!Plan {
    // The borrowed slices are not the only inputs: init would also overwrite
    // a Plan header placed inside scratch before later comparisons read it.
    if (overlaps(u8, std.mem.asBytes(proposed), scratch)) return error.Corrupt;
    _ = try shape(proposed);
    if (proposed.version != VERSION or !std.mem.eql(u8, proposed.rules, RULES)) return error.Corrupt;
    if (proposed.coverage != .holder_subset_test_only or source.coverage != .holder_subset_test_only) return error.UnsupportedCoverage;
    for (proposed.lanes, proposed.required) |lane, required| {
        if (overlaps(Point, lane, scratch) or overlaps([3]u64, required, scratch)) return error.Corrupt;
    }
    if (overlaps(Holder, proposed.holders, scratch) or overlaps(Selection, proposed.selected, scratch)) return error.Corrupt;
    var builder = try Builder.init(source, scratch, limits);
    if (proposed.source_length != builder.binding.length or !std.mem.eql(u8, &proposed.source_digest, &builder.binding.digest)) return error.Corrupt;
    var fresh = try builder.finish();
    for (fresh.lanes, proposed.lanes, fresh.required, proposed.required) |actual, given, actual_required, given_required| {
        if (actual.len != given.len or actual_required.len != given_required.len) return error.Corrupt;
        for (actual, given, actual_required, given_required) |a, b, ar, br| {
            try builder.charge(1);
            if (!std.meta.eql(a, b) or !std.meta.eql(ar, br)) return error.Corrupt;
        }
    }
    if (fresh.holders.len != proposed.holders.len or fresh.selected.len != proposed.selected.len) return error.Corrupt;
    for (fresh.holders, proposed.holders) |a, b| {
        try builder.charge(1);
        if (!std.meta.eql(a, b)) return error.Corrupt;
    }
    for (fresh.selected, proposed.selected) |a, b| {
        try builder.charge(1);
        if (!std.meta.eql(a, b)) return error.Corrupt;
    }
    try builder.charge(@as(u64, @intCast(source.points.len)) * 4 + 3);
    _ = try preflight(&fresh);
    fresh.metrics = builder.metrics;
    return fresh;
}

pub const Builder = struct {
    source: Source,
    storage: *Storage,
    limits: Limits,
    binding: Binding = undefined,
    counts: [3]usize = .{ 0, 0, 0 },
    offsets: [3]usize = .{ 0, 0, 0 },
    holder_offsets: [3]usize = .{ 0, 0, 0 },
    holder_counts: [3]usize = .{ 0, 0, 0 },
    holder_count: usize = 0,
    failure_count: usize = 0,
    selected_count: usize = 0,
    metrics: Metrics = .{},
    finished: bool = false,

    pub fn init(source: Source, storage: *Storage, limits: Limits) Error!Builder {
        try checkLimits(limits);
        if (source.coverage != .holder_subset_test_only) return error.UnsupportedCoverage;
        if (source.points.len > limits.nodes or source.edges.len > limits.edges or source.identity.len > MAX_SOURCE_BYTES) return error.Exhausted;
        if (overlaps(Point, source.points, storage) or overlaps(RuleEdge, source.edges, storage) or overlaps(u8, source.identity, storage)) return error.Corrupt;
        var self = Builder{ .source = source, .storage = storage, .limits = limits };
        self.metrics.nodes = source.points.len;
        self.metrics.rule_edges = source.edges.len;
        @memset(storage.present[0..source.points.len], false);
        for (source.points) |p| {
            try self.charge(1);
            self.counts[ri(p.role)] += 1;
        }
        self.offsets = .{ 0, self.counts[0], self.counts[0] + self.counts[1] };
        // Direct coordinate placement: bounded O(n), no sort or drain-order tie.
        for (source.points, 0..) |p, input_index| {
            try self.charge(1);
            const r = ri(p.role);
            if (p.seq == 0 or p.seq > self.counts[r]) return error.Corrupt;
            const idx = self.offsets[r] + @as(usize, @intCast(p.seq - 1));
            if (storage.present[idx]) return error.Corrupt;
            storage.present[idx] = true;
            storage.points[idx] = p;
            storage.source_order[idx] = @intCast(input_index);
            storage.required[idx] = .{ 0, 0, 0 };
        }
        try self.validateGrammar();
        self.binding = try self.hashSource();
        self.metrics.source_bytes = self.binding.length;
        for (source.edges) |edge| try self.add(.{ .source = edge.source, .target = edge.target });
        try self.rebuild();
        try self.parseClaims();
        return self;
    }

    fn charge(self: *Builder, amount: u64) Error!void {
        if (amount > self.limits.steps - self.metrics.steps) return error.Exhausted;
        self.metrics.steps += amount;
    }
    fn candidate(self: *Builder) Error!void {
        if (self.metrics.candidates >= self.limits.candidates) return error.Exhausted;
        self.metrics.candidates += 1;
    }
    fn nodeIndex(self: *const Builder, coord: Coord) Error!usize {
        const r = ri(coord.role);
        if (coord.seq == 0 or coord.seq > self.counts[r]) return error.Corrupt;
        return self.offsets[r] + @as(usize, @intCast(coord.seq - 1));
    }
    fn validateGrammar(self: *Builder) Error!void {
        for (roles) |role| {
            const r = ri(role);
            var operation: u64 = 0;
            var point: u64 = 0;
            var count: u64 = 0;
            var open = false;
            for (self.storage.points[self.offsets[r]..][0..self.counts[r]], 0..) |p, q| {
                try self.charge(1);
                if (p.seq != q + 1 or p.role != role or p.count < 2 or p.count > self.counts[r]) return error.Corrupt;
                if (p.site == .unknown) return error.UnsupportedSemanticFamily;
                if (!open) {
                    if (p.operation != operation + 1 or p.point != 1 or p.kind != .begin) return error.Corrupt;
                    operation = p.operation;
                    count = p.count;
                } else {
                    const expected: Kind = if (p.point == count) .end else .checkpoint;
                    if (p.operation != operation or p.point != point + 1 or p.count != count or p.kind != expected or p.point > count) return error.Corrupt;
                }
                point = p.point;
                open = p.kind != .end;
                if (p.kind != .checkpoint and (p.site != .generic or p.edge != .none or p.value != null or p.index != 0 or p.generation != 0)) return error.Corrupt;
            }
            if (open) return error.Corrupt;
        }
    }

    fn add(self: *Builder, edge: Edge) Error!void {
        try self.charge(1);
        _ = try self.nodeIndex(edge.source);
        const target = try self.nodeIndex(edge.target);
        if (edge.source.role == edge.target.role and edge.source.seq >= edge.target.seq) return error.Corrupt;
        const r = ri(edge.source.role);
        self.storage.required[target][r] = @max(self.storage.required[target][r], edge.source.seq);
    }

    /// Simulated three-head walk over checkpoints, never whole operations.
    fn walk(self: *Builder) Error!bool {
        for (roles) |role| {
            const r = ri(role);
            for (self.storage.required[self.offsets[r]..][0..self.counts[r]], 1..) |req, q| {
                try self.charge(1);
                for (req, self.counts) |need, count| if (need > count) return error.Corrupt;
                if (req[r] >= q) return error.Corrupt;
            }
        }
        var verified = [_]u64{ 0, 0, 0 };
        var written: usize = 0;
        while (written < self.source.points.len) {
            var advanced = false;
            for (roles) |role| {
                try self.charge(1);
                const r = ri(role);
                if (verified[r] == self.counts[r]) continue;
                const idx = self.offsets[r] + @as(usize, @intCast(verified[r]));
                var ready = true;
                for (self.storage.required[idx], verified) |need, have| if (need > have) {
                    ready = false;
                    break;
                };
                if (!ready) continue;
                verified[r] += 1;
                self.storage.schedule[written] = .{ .role = role, .seq = verified[r] };
                written += 1;
                advanced = true;
                break;
            }
            if (!advanced) return false;
        }
        return true;
    }

    fn rebuild(self: *Builder) Error!void {
        self.metrics.rebuilds += 1;
        if (!try self.walk()) return error.Corrupt;
        for (self.storage.ancestors[0..self.source.points.len]) |*ancestors| ancestors.* = .{ 0, 0, 0 };
        for (self.storage.schedule[0..self.source.points.len]) |coord| {
            const idx = try self.nodeIndex(coord);
            var needs = self.storage.required[idx];
            needs[ri(coord.role)] = @max(needs[ri(coord.role)], coord.seq - 1);
            for (needs, roles) |seq, role| {
                if (seq == 0) continue;
                const pr = ri(role);
                self.storage.ancestors[idx][pr] = @max(self.storage.ancestors[idx][pr], seq);
                const predecessor = try self.nodeIndex(.{ .role = role, .seq = seq });
                for (self.storage.ancestors[predecessor], 0..) |value, rr| {
                    try self.charge(1);
                    self.storage.ancestors[idx][rr] = @max(self.storage.ancestors[idx][rr], value);
                }
            }
        }
    }

    pub fn reaches(self: *Builder, a: Coord, b: Coord) Error!bool {
        try self.charge(1);
        _ = try self.nodeIndex(a);
        const bidx = try self.nodeIndex(b);
        return std.meta.eql(a, b) or self.storage.ancestors[bidx][ri(a.role)] >= a.seq;
    }

    /// At most two new edges. Pairwise checks alone are insufficient: a new
    /// cycle may use both additions. No graph copy or traversal per candidate.
    pub fn trial(self: *Builder, edges: []const Edge) Error!bool {
        if (self.finished) return error.Corrupt;
        if (edges.len > 2) return error.Corrupt;
        try self.candidate();
        for (edges) |edge| if (try self.reaches(edge.target, edge.source)) return false;
        if (edges.len == 2 and try self.reaches(edges[0].target, edges[1].source) and try self.reaches(edges[1].target, edges[0].source)) return false;
        return true;
    }

    /// Commits cumulatively and rebuilds reachability only for a genuinely new
    /// bound. Callers cannot turn a manually modified graph into source authority:
    /// admit always repeats this module's complete source derivation.
    pub fn commit(self: *Builder, edges: []const Edge) Error!void {
        if (self.finished) return error.Corrupt;
        if (edges.len > 2) return error.Corrupt;
        var changed = false;
        for (edges) |edge| {
            if (!try self.reaches(edge.source, edge.target)) {
                try self.add(edge);
                changed = true;
            }
        }
        if (changed) try self.rebuild();
    }

    fn parseClaims(self: *Builder) Error!void {
        for (roles) |role| {
            const r = ri(role);
            self.holder_offsets[r] = self.holder_count;
            const lane = self.storage.points[self.offsets[r]..][0..self.counts[r]];
            var active: ?usize = null;
            var i: usize = 0;
            while (i < lane.len) {
                try self.charge(1);
                const p = lane[i];
                const family = familyOf(p.site) orelse {
                    i += 1;
                    continue;
                };
                if (i + 1 >= lane.len) return error.Corrupt;
                const after = lane[i + 1];
                if (p.kind != .checkpoint or p.edge != .before or after.kind != .checkpoint or after.edge != .after or after.site != p.site or after.operation != p.operation or after.index != p.index or after.generation != p.generation) return error.Corrupt;
                if (role != familyRole(family)) return error.Corrupt;
                if (isClaim(p.site)) {
                    // This also applies to FAILED worker claims.
                    if (family == .worker_claim and (p.index != 0 or p.generation != 0)) return error.Corrupt;
                    if (p.value != null or after.value == null or after.value.? > 1 or active != null) return error.Corrupt;
                    if (after.value.? == 1) {
                        if (self.failure_count >= self.limits.failures) return error.Exhausted;
                        self.storage.failures[self.failure_count] = .{ .family = family, .role = role, .before = p.coord(), .after = after.coord() };
                        self.failure_count += 1;
                    } else active = i;
                } else {
                    const claim_index = active orelse return error.Corrupt;
                    const claim = lane[claim_index];
                    const acquired = lane[claim_index + 1];
                    if (p.value == null or after.value == null or p.value.? != 0 or after.value.? != 0 or familyOf(claim.site).? != family) return error.Corrupt;
                    if (claim.operation != p.operation) return error.Corrupt;
                    if (family != .worker_claim and (claim.index != p.index or claim.generation != p.generation)) return error.Corrupt;
                    // Worker release generation is the actual completed job.
                    if (family == .worker_claim and (claim.index != 0 or claim.generation != 0 or p.index != 0)) return error.Corrupt;
                    if (self.holder_count >= self.limits.holders) return error.Exhausted;
                    self.storage.holders[self.holder_count] = .{ .family = family, .role = role, .claim_before = claim.coord(), .claim_after = acquired.coord(), .idle_before = p.coord(), .idle_after = after.coord() };
                    self.holder_count += 1;
                    self.holder_counts[r] += 1;
                    active = null;
                }
                i += 2;
            }
            if (active != null) return error.Corrupt;
        }
        self.metrics.holders = self.holder_count;
        self.metrics.failures = self.failure_count;
    }

    pub fn finish(self: *Builder) Error!Plan {
        if (self.finished) return error.Corrupt;
        @memset(self.storage.unresolved[0..self.failure_count], true);
        var left = self.failure_count;
        while (left != 0) {
            var progressed = false;
            for (self.storage.failures[0..self.failure_count], 0..) |failure, f| {
                try self.charge(1);
                if (!self.storage.unresolved[f]) continue;
                var compatible: usize = 0;
                var chosen: usize = 0;
                var chosen_edges: [2]Edge = undefined;
                for (self.storage.holders[0..self.holder_count], 0..) |holder, h| {
                    try self.charge(1);
                    if (holder.role == failure.role) continue;
                    const edges = [_]Edge{
                        .{ .source = holder.claim_after, .target = failure.before },
                        .{ .source = failure.after, .target = holder.idle_before },
                    };
                    if (try self.trial(&edges)) {
                        compatible += 1;
                        chosen = h;
                        chosen_edges = edges;
                        if (compatible == 2) break;
                    }
                }
                if (compatible == 0) return error.UnsupportedWitness;
                if (compatible == 1) {
                    try self.commit(&chosen_edges);
                    self.storage.selected[self.selected_count] = .{ .failed_before = failure.before, .holder_claim_before = self.storage.holders[chosen].claim_before };
                    self.selected_count += 1;
                    self.storage.unresolved[f] = false;
                    left -= 1;
                    progressed = true;
                }
            }
            if (left != 0 and !progressed) return error.UnsupportedWitness;
        }
        // Merge ALL holders, including successes named by no failed claim.
        // Stable C then W chooses a replay witness, never an ambiguous identity.
        var heads = [_]usize{ 0, 0, 0 };
        var previous: ?Holder = null;
        var merged: usize = 0;
        const owner_roles = [_]Role{ .control, .worker };
        while (merged < self.holder_count) {
            var selected_holder: ?Holder = null;
            var selected_edges: [2]Edge = undefined;
            var selected_edges_len: usize = 0;
            for (owner_roles) |role| {
                try self.charge(1);
                const r = ri(role);
                if (heads[r] == self.holder_counts[r]) continue;
                const holder = self.storage.holders[self.holder_offsets[r] + heads[r]];
                const peer: Role = if (role == .control) .worker else .control;
                const pr = ri(peer);
                var edges: [2]Edge = undefined;
                var length: usize = 0;
                if (previous) |p| {
                    edges[length] = .{ .source = p.idle_after, .target = holder.claim_before };
                    length += 1;
                }
                if (heads[pr] < self.holder_counts[pr]) {
                    const next_peer = self.storage.holders[self.holder_offsets[pr] + heads[pr]];
                    edges[length] = .{ .source = holder.idle_after, .target = next_peer.claim_before };
                    length += 1;
                }
                // The Python model evaluates both candidates before choosing C.
                // Preserve that work/candidate accounting and fail-closed budget.
                if (try self.trial(edges[0..length])) {
                    if (selected_holder == null) {
                        selected_holder = holder;
                        @memcpy(selected_edges[0..length], edges[0..length]);
                        selected_edges_len = length;
                    }
                }
            }
            const holder = selected_holder orelse return error.UnsupportedWitness;
            try self.commit(selected_edges[0..selected_edges_len]);
            heads[ri(holder.role)] += 1;
            previous = holder;
            merged += 1;
        }
        if (!try self.walk()) return error.Corrupt;
        const final_binding = try self.hashSource();
        if (!std.meta.eql(final_binding, self.binding)) return error.Corrupt;
        var plan = Plan{
            .source_length = self.binding.length,
            .source_digest = self.binding.digest,
            .lanes = undefined,
            .required = undefined,
            .holders = self.storage.holders[0..self.holder_count],
            .selected = self.storage.selected[0..self.selected_count],
            .metrics = self.metrics,
        };
        for (roles) |role| {
            const r = ri(role);
            plan.lanes[r] = self.storage.points[self.offsets[r]..][0..self.counts[r]];
            plan.required[r] = self.storage.required[self.offsets[r]..][0..self.counts[r]];
        }
        // Deliberately exercise the existing consumer, with a separately fresh
        // simulated cursor. This is graph validation only, not effect permission.
        try self.charge(@as(u64, @intCast(self.source.points.len)) * 4 + 3);
        _ = try preflight(&plan);
        plan.metrics = self.metrics;
        self.finished = true;
        return plan;
    }

    /// Canonical field-wise bytes, independent of Point padding, host endianness
    /// and source drain order. All scalar widths/order/tags below are fixed.
    /// This is a test-local binding format, not a proposed runtime wire format.
    fn hashSource(self: *Builder) Error!Binding {
        var hash = CanonicalHash{};
        try hash.bytes("controlled-host-plan-source\x00");
        try hash.integer(VERSION);
        try hash.string(RULES);
        try hash.integer(@intFromEnum(self.source.coverage));
        try hash.string(self.source.identity);
        try hash.integer(self.source.points.len);
        try self.charge(@as(u64, @intCast(self.source.identity.len / 64)) + 1);
        for (self.storage.source_order[0..self.source.points.len]) |source_index| {
            try self.charge(1);
            // Read original source again, not our copied output nodes.
            const p = self.source.points[source_index];
            try hash.integer(@intFromEnum(p.role));
            try hash.integer(p.seq);
            try hash.integer(p.operation);
            try hash.integer(p.point);
            try hash.integer(p.count);
            try hash.integer(kindTag(p.kind));
            try hash.integer(@intFromEnum(p.site));
            try hash.integer(@intFromEnum(p.edge));
            try hash.integer(@intFromBool(p.value != null));
            try hash.integer(p.value orelse 0);
            try hash.integer(p.index);
            try hash.integer(p.generation);
        }
        try hash.integer(self.source.edges.len);
        for (self.source.edges) |edge| {
            try self.charge(1);
            try hash.integer(@intFromEnum(edge.source.role));
            try hash.integer(edge.source.seq);
            try hash.integer(@intFromEnum(edge.target.role));
            try hash.integer(edge.target.seq);
            try hash.integer(edge.reason);
        }
        return .{ .length = hash.length, .digest = hash.sha.finalResult() };
    }
};

const CanonicalHash = struct {
    sha: std.crypto.hash.sha2.Sha256 = std.crypto.hash.sha2.Sha256.init(.{}),
    length: u64 = 0,
    fn bytes(self: *CanonicalHash, value: []const u8) Error!void {
        if (value.len > MAX_SOURCE_BYTES - self.length) return error.Exhausted;
        self.sha.update(value);
        self.length += @intCast(value.len);
    }
    fn integer(self: *CanonicalHash, value: u64) Error!void {
        var raw: [8]u8 = undefined;
        std.mem.writeInt(u64, &raw, value, .little);
        try self.bytes(&raw);
    }
    fn string(self: *CanonicalHash, value: []const u8) Error!void {
        try self.integer(@intCast(value.len));
        try self.bytes(value);
    }
};

fn ri(role: Role) usize {
    return @intFromEnum(role);
}
fn kindTag(kind: Kind) u64 {
    return switch (kind) {
        .begin => 0,
        .checkpoint => 1,
        .end => 2,
    };
}
fn familyOf(site: Site) ?Family {
    return switch (site) {
        .worker_claim, .worker_idle => .worker_claim,
        .service_prepare_claim, .service_prepare_idle => .service_prepare_claim,
        .stream_close_claim, .stream_close_idle => .stream_close_claim,
        .generic, .trusted_rule_endpoint, .unknown => null,
    };
}
fn isClaim(site: Site) bool {
    return switch (site) {
        .worker_claim, .service_prepare_claim, .stream_close_claim => true,
        else => false,
    };
}
fn familyRole(family: Family) Role {
    return switch (family) {
        .worker_claim, .service_prepare_claim => .worker,
        .stream_close_claim => .control,
    };
}
fn checkLimits(limits: Limits) Error!void {
    if (limits.nodes > MAX_NODES or limits.edges > MAX_EDGES or limits.holders > MAX_HOLDERS or limits.failures > MAX_FAILURES or limits.candidates > MAX_CANDIDATES or limits.steps > MAX_STEPS) return error.Exhausted;
}
fn shape(plan: *const Plan) Error!usize {
    var total: usize = 0;
    for (plan.lanes, plan.required) |lane, required| {
        if (lane.len > MAX_NODES - total or required.len != lane.len) return error.Corrupt;
        total += lane.len;
    }
    if (plan.holders.len > MAX_HOLDERS or plan.selected.len > MAX_FAILURES) return error.Corrupt;
    return total;
}
fn overlaps(comptime T: type, values: []const T, storage: *Storage) bool {
    if (values.len == 0) return false;
    const a = @intFromPtr(values.ptr);
    const b = @intFromPtr(storage);
    const size = std.math.mul(usize, values.len, @sizeOf(T)) catch return true;
    const end = std.math.add(usize, a, size) catch return true;
    return a < b + @sizeOf(Storage) and b < end;
}

// Small fixtures use caller-owned heap storage so tests do not hide a huge stack.
fn fixtureOperation(comptime n: usize, role: Role, operation: u64, start: u64, facts: [n]Point) [n + 2]Point {
    var out: [n + 2]Point = undefined;
    for (&out, 0..) |*p, i| {
        p.* = .{ .role = role, .seq = start + i, .operation = operation, .point = i + 1, .count = n + 2, .kind = if (i == 0) .begin else if (i == n + 1) .end else .checkpoint };
        if (i > 0 and i <= n) {
            const sample = facts[i - 1];
            p.site = sample.site;
            p.edge = sample.edge;
            p.value = sample.value;
            p.index = sample.index;
            p.generation = sample.generation;
        }
    }
    return out;
}
fn fact(site: Site, edge: EdgeKind, value: ?u64) Point {
    return .{ .role = .control, .seq = 0, .operation = 0, .point = 0, .count = 0, .kind = .checkpoint, .site = site, .edge = edge, .value = value };
}
fn controlHolder() [6]Point {
    return fixtureOperation(4, .control, 1, 1, .{
        fact(.stream_close_claim, .before, null), fact(.stream_close_claim, .after, 0),
        fact(.stream_close_idle, .before, 0),     fact(.stream_close_idle, .after, 0),
    });
}
fn workerFailed() [4]Point {
    return fixtureOperation(2, .worker, 1, 1, .{ fact(.worker_claim, .before, null), fact(.worker_claim, .after, 1) });
}

test "bounded holder plan uniquely brackets busy claim and consumes existing cursor" {
    const storage = try std.testing.allocator.create(Storage);
    defer std.testing.allocator.destroy(storage);
    const points = controlHolder() ++ workerFailed();
    const plan = try compile(.{ .points = &points }, storage, .{});
    try std.testing.expectEqual(@as(usize, 1), plan.selected.len);
    try std.testing.expectEqualDeep(Selection{ .failed_before = .{ .role = .worker, .seq = 2 }, .holder_claim_before = .{ .role = .control, .seq = 2 } }, plan.selected[0]);
    const validation = try preflight(&plan);
    try std.testing.expectEqual(@as(u64, 10), validation.node_count);
    try std.testing.expectEqual(@as(u64, 13), validation.source_reads);
    var execution = try cursor.Cursor.init(plan.cursorSource(), try plan.cursorLimits());
    try std.testing.expectEqual([3]u64{ 0, 0, 0 }, execution.verified);
    while (try execution.peek()) |node| {
        if (node.role == .worker and node.seq == 2) try std.testing.expect(execution.verified[0] >= 3);
        if (node.role == .control and node.seq == 4) try std.testing.expect(execution.verified[2] >= 3);
        // Test simulation only; no native capability/result is supplied.
        try execution.acceptVerified(node);
    }
    try std.testing.expectEqual(@sizeOf(Storage), plan.metrics.storage_bytes);
}

test "one control call waits for later worker operation at checkpoints without false operation cycle" {
    const storage = try std.testing.allocator.create(Storage);
    defer std.testing.allocator.destroy(storage);
    const opaque_fact = fact(.trusted_rule_endpoint, .none, null);
    const points = fixtureOperation(4, .control, 1, 1, .{ opaque_fact, opaque_fact, opaque_fact, opaque_fact }) ++ fixtureOperation(1, .worker, 1, 1, .{opaque_fact}) ++ fixtureOperation(3, .worker, 2, 4, .{ opaque_fact, opaque_fact, opaque_fact });
    const edges = [_]RuleEdge{
        .{ .source = .{ .role = .control, .seq = 2 }, .target = .{ .role = .worker, .seq = 5 }, .reason = 1 },
        .{ .source = .{ .role = .worker, .seq = 7 }, .target = .{ .role = .control, .seq = 4 }, .reason = 2 },
    };
    const plan = try compile(.{ .points = &points, .edges = &edges }, storage, .{});
    var execution = try cursor.Cursor.init(plan.cursorSource(), try plan.cursorLimits());
    while (try execution.peek()) |node| {
        if (node.role == .control and node.seq == 4) {
            try std.testing.expect(execution.verified[2] >= 7);
            try std.testing.expectEqual(@as(u64, 3), execution.verified[0]);
        }
        try execution.acceptVerified(node);
    }
    try std.testing.expectEqual(@as(u64, points.len), (try preflight(&plan)).node_count);
}

test "source mutation and graph-valid dropped holder bound cannot pass source-bound admission" {
    const storage = try std.testing.allocator.create(Storage);
    defer std.testing.allocator.destroy(storage);
    const scratch = try std.testing.allocator.create(Storage);
    defer std.testing.allocator.destroy(scratch);
    const points = controlHolder() ++ workerFailed();
    const source = Source{ .points = &points };
    const plan = try compile(source, storage, .{});
    _ = try admit(source, &plan, scratch, .{});
    try std.testing.expectError(error.Corrupt, admit(.{ .points = &points, .identity = "different original" }, &plan, scratch, .{}));
    // Graph-only preflight accepts this acyclic weakened graph. Admission does not.
    for (storage.required[0..points.len]) |*required| required.* = .{ 0, 0, 0 };
    try std.testing.expectEqual(@as(u64, points.len), (try preflight(&plan)).node_count);
    try std.testing.expectError(error.Corrupt, admit(source, &plan, scratch, .{}));
}

test "finished builder rejects mutation and second finish without changing returned plan" {
    const storage = try std.testing.allocator.create(Storage);
    defer std.testing.allocator.destroy(storage);
    const points = controlHolder() ++ workerFailed();
    var builder = try Builder.init(.{ .points = &points }, storage, .{});
    const plan = try builder.finish();
    const before_plan = plan;
    const before_required = storage.required[0..points.len].*;
    const before_metrics = builder.metrics;
    const edges = [_]Edge{.{
        .source = .{ .role = .control, .seq = 6 },
        .target = .{ .role = .worker, .seq = 4 },
    }};
    try std.testing.expectError(error.Corrupt, builder.commit(&edges));
    try std.testing.expectError(error.Corrupt, builder.trial(&edges));
    try std.testing.expectError(error.Corrupt, builder.finish());
    try std.testing.expectEqualDeep(before_plan, plan);
    try std.testing.expectEqualDeep(before_required, storage.required[0..points.len].*);
    try std.testing.expectEqualDeep(before_metrics, builder.metrics);
    try std.testing.expectEqual(@as(u64, points.len), (try preflight(&plan)).node_count);
}

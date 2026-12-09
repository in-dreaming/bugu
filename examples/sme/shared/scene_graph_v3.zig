//! Unintegrated, pure V3 graph and route qualification. No IO, allocation, bank,
//! runtime, admission, JSON schema, or hashing protocol. V1/V2 entry points do not
//! import this module. Track counts are structural only; the adapter must still
//! validate actual layers, all 16 source/catalog records, and existing budgets.
const std = @import("std");
pub const cue_timing = @import("scene_cue_timing_v1.zig");

pub const min_states: usize = 2;
pub const max_states: usize = 8;
pub const max_edges: usize = 8;
pub const max_tracks_per_state: usize = 4;
pub const max_total_tracks: usize = 16;
pub const max_route_hops: usize = 8;
pub const max_route_states: usize = max_route_hops + 1;

/// State IDs and segment IDs have separate namespaces, each unique within a graph.
pub const State = struct {
    id: u64 = 0,
    segment_id: u64 = 0,
    track_count: usize = 0,
};

/// This type represents DIRECT edges only. No implicit or intermediate path is
/// supported. Adapters must reject other transition kinds before constructing it.
pub const DirectEdge = struct {
    id: u64 = 0,
    from: u64 = 0,
    to: u64 = 0,
};

/// Borrowed only during init; Graph retains no slices into this input.
pub const Spec = struct {
    initial_state_id: u64,
    states: []const State,
    edges: []const DirectEdge,
};

pub const Error = error{
    InvalidStateCount,
    InvalidEdgeCount,
    ZeroStateId,
    DuplicateStateId,
    ZeroSegmentId,
    DuplicateSegmentId,
    InvalidTrackCount,
    TooManyTotalTracks,
    ZeroInitialStateId,
    UnknownInitialStateId,
    ZeroEdgeId,
    DuplicateEdgeId,
    ZeroEdgeFromStateId,
    ZeroEdgeToStateId,
    UnknownEdgeFromStateId,
    UnknownEdgeToStateId,
    SelfEdge,
    DuplicateEdgePair,
    UnreachableState,
    InvalidRouteStateCount,
    InvalidRouteEdgeCount,
    ZeroRouteStateId,
    UnknownRouteStateId,
    RouteMustStartAtInitial,
    MissingRouteEdge,
    RouteEdgeIdMismatch,
};

pub const Field = enum {
    none,
    states,
    edges,
    state_id,
    segment_id,
    track_count,
    initial_state_id,
    edge_id,
    edge_from,
    edge_to,
    edge_pair,
    route_states,
    route_edges,
    route_state_id,
    route_edge_id,
};

/// Indexes refer to the submitted order. related_index identifies the previous
/// duplicate, or the preceding route state for a missing hop. Reset on each call.
pub const Diagnostic = struct {
    field: Field = .none,
    index: ?usize = null,
    related_index: ?usize = null,
};

fn fail(diag: ?*Diagnostic, field: Field, index: ?usize, related: ?usize, err: Error) Error {
    if (diag) |d| d.* = .{ .field = field, .index = index, .related_index = related };
    return err;
}

fn reset(diag: ?*Diagnostic) void {
    if (diag) |d| d.* = .{};
}

/// Owned exact route, in traversal order, including repeated states/edges.
/// Construct via Graph.route or Graph.defaultRoute. No padding is semantically
/// significant; validateBoundRoute checks the active states and exact edge IDs.
pub const Route = struct {
    state_ids: [max_route_states]u64 = @splat(0),
    state_count: usize = 0,
    edge_ids: [max_route_hops]u64 = @splat(0),
    edge_count: usize = 0,

    pub fn states(self: *const Route) []const u64 {
        return self.state_ids[0..self.state_count];
    }

    pub fn edges(self: *const Route) []const u64 {
        return self.edge_ids[0..self.edge_count];
    }
};

pub const Coverage = struct {
    /// Unique actually traversed edge IDs, sorted by stable ID, not all graph edges.
    edge_ids: [max_edges]u64 = @splat(0),
    covered_edge_count: usize = 0,
    graph_edge_count: usize,
    covers_all_graph_edges: bool,

    pub fn edges(self: *const Coverage) []const u64 {
        return self.edge_ids[0..self.covered_edge_count];
    }
};

pub const DefaultRoute = struct {
    route: Route,
    stop_reason: enum { sink, hop_limit },
    coverage: Coverage,
};

/// Exact, owned, canonical in-memory semantic value. Ordering of submitted states
/// and edges does not affect it. Not a serialization or hashing contract: padding,
/// endianness, representation, and raw bytes must not be used as a wire format.
pub const SemanticSnapshot = struct {
    initial_state_id: u64,
    states: [max_states]State,
    state_count: usize,
    edges: [max_edges]DirectEdge,
    edge_count: usize,
    total_track_count: usize,

    pub fn eql(self: *const SemanticSnapshot, other: *const SemanticSnapshot) bool {
        return std.meta.eql(self.*, other.*);
    }
};

/// Validated, fixed-capacity owned value. Construct with init; do not fabricate or
/// mutate its storage/count fields. Accessor slices refer to this Graph, never to
/// caller input. Copying the value also copies all graph data. This is an internal
/// trusted value, not an independent admission boundary or an admission token.
/// Production adapters must reconstruct and validate from the source/bank each
/// time, and must not accept a supplied Graph snapshot as proof of admission.
pub const Graph = struct {
    initial_state_id: u64,
    state_storage: [max_states]State,
    state_count: usize,
    edge_storage: [max_edges]DirectEdge,
    edge_count: usize,
    total_track_count: usize,

    pub fn init(spec: Spec, diag: ?*Diagnostic) Error!Graph {
        reset(diag);
        if (spec.states.len < min_states or spec.states.len > max_states)
            return fail(diag, .states, null, null, error.InvalidStateCount);
        if (spec.edges.len == 0 or spec.edges.len > max_edges)
            return fail(diag, .edges, null, null, error.InvalidEdgeCount);
        var result: Graph = .{
            .initial_state_id = spec.initial_state_id,
            .state_storage = @splat(.{}),
            .state_count = spec.states.len,
            .edge_storage = @splat(.{}),
            .edge_count = spec.edges.len,
            .total_track_count = 0,
        };
        for (spec.states, 0..) |state, i| {
            if (state.id == 0) return fail(diag, .state_id, i, null, error.ZeroStateId);
            if (state.segment_id == 0) return fail(diag, .segment_id, i, null, error.ZeroSegmentId);
            if (state.track_count == 0 or state.track_count > max_tracks_per_state)
                return fail(diag, .track_count, i, null, error.InvalidTrackCount);
            for (spec.states[0..i], 0..) |prior, j| {
                if (state.id == prior.id) return fail(diag, .state_id, i, j, error.DuplicateStateId);
                if (state.segment_id == prior.segment_id) return fail(diag, .segment_id, i, j, error.DuplicateSegmentId);
            }
            result.total_track_count += state.track_count;
            if (result.total_track_count > max_total_tracks)
                return fail(diag, .track_count, i, null, error.TooManyTotalTracks);
            result.state_storage[i] = state;
        }
        if (spec.initial_state_id == 0)
            return fail(diag, .initial_state_id, null, null, error.ZeroInitialStateId);
        const initial_index = result.stateIndex(spec.initial_state_id) orelse
            return fail(diag, .initial_state_id, null, null, error.UnknownInitialStateId);
        for (spec.edges, 0..) |edge, i| {
            if (edge.id == 0) return fail(diag, .edge_id, i, null, error.ZeroEdgeId);
            if (edge.from == 0) return fail(diag, .edge_from, i, null, error.ZeroEdgeFromStateId);
            if (edge.to == 0) return fail(diag, .edge_to, i, null, error.ZeroEdgeToStateId);
            if (result.stateIndex(edge.from) == null)
                return fail(diag, .edge_from, i, null, error.UnknownEdgeFromStateId);
            if (result.stateIndex(edge.to) == null)
                return fail(diag, .edge_to, i, null, error.UnknownEdgeToStateId);
            if (edge.from == edge.to) return fail(diag, .edge_pair, i, null, error.SelfEdge);
            for (spec.edges[0..i], 0..) |prior, j| {
                if (edge.id == prior.id) return fail(diag, .edge_id, i, j, error.DuplicateEdgeId);
                if (edge.from == prior.from and edge.to == prior.to)
                    return fail(diag, .edge_pair, i, j, error.DuplicateEdgePair);
            }
            result.edge_storage[i] = edge;
        }
        // Directed reachability only: branches, sinks and cycles are all legal.
        var reachable: [max_states]bool = @splat(false);
        reachable[initial_index] = true;
        for (0..result.state_count) |_| {
            var changed = false;
            for (result.edges()) |edge| {
                const from = result.stateIndex(edge.from).?;
                const to = result.stateIndex(edge.to).?;
                if (reachable[from] and !reachable[to]) {
                    reachable[to] = true;
                    changed = true;
                }
            }
            if (!changed) break;
        }
        for (reachable[0..result.state_count], 0..) |seen, i| {
            if (!seen) return fail(diag, .state_id, i, null, error.UnreachableState);
        }
        return result;
    }

    pub fn states(self: *const Graph) []const State {
        return self.state_storage[0..self.state_count];
    }

    pub fn edges(self: *const Graph) []const DirectEdge {
        return self.edge_storage[0..self.edge_count];
    }

    pub fn stateIndex(self: *const Graph, id: u64) ?usize {
        for (self.states(), 0..) |state, i| if (state.id == id) return i;
        return null;
    }

    pub fn edgeForPair(self: *const Graph, from: u64, to: u64) ?DirectEdge {
        for (self.edges()) |edge| if (edge.from == from and edge.to == to) return edge;
        return null;
    }

    /// A route may stop at any state, including initial or a sink. Missing edges
    /// are errors; no return-to-initial or four-state cycle is ever synthesized.
    pub fn route(self: *const Graph, state_ids: []const u64, diag: ?*Diagnostic) Error!Route {
        reset(diag);
        if (state_ids.len == 0 or state_ids.len > max_route_states)
            return fail(diag, .route_states, null, null, error.InvalidRouteStateCount);
        var result: Route = .{ .state_count = state_ids.len, .edge_count = state_ids.len - 1 };
        for (state_ids, 0..) |id, i| {
            if (id == 0) return fail(diag, .route_state_id, i, null, error.ZeroRouteStateId);
            if (self.stateIndex(id) == null)
                return fail(diag, .route_state_id, i, null, error.UnknownRouteStateId);
            if (i == 0 and id != self.initial_state_id)
                return fail(diag, .route_state_id, i, null, error.RouteMustStartAtInitial);
            if (i > 0) {
                const edge = self.edgeForPair(state_ids[i - 1], id) orelse
                    return fail(diag, .route_state_id, i, i - 1, error.MissingRouteEdge);
                result.edge_ids[i - 1] = edge.id;
            }
            result.state_ids[i] = id;
        }
        return result;
    }

    /// Reject a previously resolved route if any traversed state/edge relation or
    /// stable edge ID has become stale. Untraversed graph changes do not make this
    /// route invalid; compare semanticSnapshot when whole-graph identity matters.
    /// This is NOT source revision or policy freshness. A future build layer must
    /// invalidate custom routes on every source revision/policy change, including
    /// changes to graph edges not traversed by this route.
    pub fn validateBoundRoute(self: *const Graph, bound: *const Route, diag: ?*Diagnostic) Error!void {
        reset(diag);
        if (bound.state_count == 0 or bound.state_count > max_route_states)
            return fail(diag, .route_states, null, null, error.InvalidRouteStateCount);
        if (bound.edge_count != bound.state_count - 1)
            return fail(diag, .route_edges, null, null, error.InvalidRouteEdgeCount);
        const expected = try self.route(bound.states(), diag);
        for (expected.edges(), 0..) |id, i| {
            if (bound.edge_ids[i] != id)
                return fail(diag, .route_edge_id, i, null, error.RouteEdgeIdMismatch);
        }
    }

    pub fn coverage(self: *const Graph, bound: *const Route, diag: ?*Diagnostic) Error!Coverage {
        try self.validateBoundRoute(bound, diag);
        return self.coverageValidated(bound);
    }

    fn coverageValidated(self: *const Graph, bound: *const Route) Coverage {
        var result: Coverage = .{ .graph_edge_count = self.edge_count, .covers_all_graph_edges = false };
        for (bound.edges()) |id| {
            if (std.mem.indexOfScalar(u64, result.edges(), id) != null) continue;
            result.edge_ids[result.covered_edge_count] = id;
            result.covered_edge_count += 1;
        }
        std.mem.sort(u64, result.edge_ids[0..result.covered_edge_count], {}, std.sort.asc(u64));
        result.covers_all_graph_edges = result.covered_edge_count == result.graph_edge_count;
        return result;
    }

    fn firstOutgoing(self: *const Graph, state_id: u64) ?DirectEdge {
        var selected: ?DirectEdge = null;
        for (self.edges()) |edge| {
            if (edge.from == state_id and (selected == null or edge.id < selected.?.id)) selected = edge;
        }
        return selected;
    }

    /// Deterministic walk: repeatedly take the real outgoing edge with the lowest
    /// stable ID. Stop at a sink or after eight hops, including on cycles. This is
    /// not exhaustive graph coverage; coverage reports exactly the used edges.
    pub fn defaultRoute(self: *const Graph) DefaultRoute {
        var result: Route = .{ .state_count = 1 };
        result.state_ids[0] = self.initial_state_id;
        while (result.edge_count < max_route_hops) {
            const edge = self.firstOutgoing(result.state_ids[result.state_count - 1]) orelse
                return .{ .route = result, .stop_reason = .sink, .coverage = self.coverageValidated(&result) };
            result.edge_ids[result.edge_count] = edge.id;
            result.edge_count += 1;
            result.state_ids[result.state_count] = edge.to;
            result.state_count += 1;
        }
        return .{
            .route = result,
            .stop_reason = if (self.firstOutgoing(result.state_ids[result.state_count - 1]) == null) .sink else .hop_limit,
            .coverage = self.coverageValidated(&result),
        };
    }

    pub fn semanticSnapshot(self: *const Graph) SemanticSnapshot {
        var result: SemanticSnapshot = .{
            .initial_state_id = self.initial_state_id,
            .states = self.state_storage,
            .state_count = self.state_count,
            .edges = self.edge_storage,
            .edge_count = self.edge_count,
            .total_track_count = self.total_track_count,
        };
        const Order = struct {
            fn state(_: void, a: State, b: State) bool {
                return a.id < b.id;
            }
            fn edge(_: void, a: DirectEdge, b: DirectEdge) bool {
                return a.id < b.id;
            }
        };
        std.mem.sort(State, result.states[0..result.state_count], {}, Order.state);
        std.mem.sort(DirectEdge, result.edges[0..result.edge_count], {}, Order.edge);
        return result;
    }
};

const testing = std.testing;
const Fixture = struct {
    states: [max_states + 1]State,
    edges: [max_edges + 1]DirectEdge,

    fn chain() Fixture {
        var result: Fixture = undefined;
        for (&result.states, 0..) |*state, i| state.* = .{ .id = 10 + i, .segment_id = 100 + i, .track_count = 1 };
        for (&result.edges, 0..) |*edge, i| edge.* = .{ .id = 1000 + i, .from = 10 + i, .to = 11 + i };
        return result;
    }

    fn spec(self: *const Fixture, count: usize) Spec {
        return .{ .initial_state_id = 10, .states = self.states[0..count], .edges = self.edges[0 .. count - 1] };
    }
};

fn expectDiagnostic(diag: Diagnostic, field: Field, index: ?usize, related: ?usize) !void {
    try testing.expectEqualDeep(Diagnostic{ .field = field, .index = index, .related_index = related }, diag);
}

test "V3 accepts explicit 2 3 4 5 and 8 state chains without closing them" {
    const fixture = Fixture.chain();
    for ([_]usize{ 2, 3, 4, 5, 8 }) |count| {
        const graph = try Graph.init(fixture.spec(count), null);
        try testing.expectEqual(count, graph.states().len);
        try testing.expectEqual(count - 1, graph.edges().len);
        try testing.expectEqual(count, graph.total_track_count);
        const default = graph.defaultRoute();
        try testing.expectEqual(.sink, default.stop_reason);
        try testing.expectEqual(count, default.route.state_count);
        try testing.expectEqual(count - 1, default.route.edge_count);
        try testing.expect(default.coverage.covers_all_graph_edges);
        try testing.expectEqual(@as(?DirectEdge, null), graph.edgeForPair(9 + count, 10));
    }
}

test "V3 bounds state and edge counts before indexing input" {
    const fixture = Fixture.chain();
    var spec = fixture.spec(8);
    var diag: Diagnostic = .{};
    for ([_]usize{ 0, 1, 9 }) |count| {
        spec.states = fixture.states[0..count];
        try testing.expectError(error.InvalidStateCount, Graph.init(spec, &diag));
        try expectDiagnostic(diag, .states, null, null);
    }
    spec.states = fixture.states[0..8];
    for ([_]usize{ 0, 9 }) |count| {
        spec.edges = fixture.edges[0..count];
        try testing.expectError(error.InvalidEdgeCount, Graph.init(spec, &diag));
        try expectDiagnostic(diag, .edges, null, null);
    }
}

test "V3 per-state tracks are 1 through 4 and total is at most 16" {
    var fixture = Fixture.chain();
    for (1..5) |count| {
        fixture.states[0].track_count = count;
        _ = try Graph.init(fixture.spec(2), null);
    }
    var diag: Diagnostic = .{};
    for ([_]usize{ 0, 5, std.math.maxInt(usize) }) |count| {
        fixture.states[0].track_count = count;
        try testing.expectError(error.InvalidTrackCount, Graph.init(fixture.spec(2), &diag));
        try expectDiagnostic(diag, .track_count, 0, null);
    }
    for (fixture.states[0..8]) |*state| state.track_count = 2;
    const graph = try Graph.init(fixture.spec(8), null);
    try testing.expectEqual(@as(usize, 16), graph.total_track_count);
    fixture.states[7].track_count = 3;
    try testing.expectError(error.TooManyTotalTracks, Graph.init(fixture.spec(8), &diag));
    try expectDiagnostic(diag, .track_count, 7, null);
    for (fixture.states[0..4]) |*state| state.track_count = 4;
    try testing.expectEqual(@as(usize, 16), (try Graph.init(fixture.spec(4), null)).total_track_count);
    // The next end-to-end slice may move one of the original 4x4 tracks into a
    // fifth state. This only checks counts; it does not perform a source move.
    for ([_]usize{ 3, 4, 4, 4, 1 }, 0..) |count, i| fixture.states[i].track_count = count;
    try testing.expectEqual(@as(usize, 16), (try Graph.init(fixture.spec(5), null)).total_track_count);
    fixture.states[0].track_count = 4;
    try testing.expectError(error.TooManyTotalTracks, Graph.init(fixture.spec(5), &diag));
    try expectDiagnostic(diag, .track_count, 4, null);
}

test "V3 stable state and segment IDs are nonzero and separately unique" {
    var fixture = Fixture.chain();
    var diag: Diagnostic = .{};
    fixture.states[1].id = 0;
    try testing.expectError(error.ZeroStateId, Graph.init(fixture.spec(3), &diag));
    try expectDiagnostic(diag, .state_id, 1, null);
    fixture = Fixture.chain();
    fixture.states[2].id = fixture.states[0].id;
    try testing.expectError(error.DuplicateStateId, Graph.init(fixture.spec(3), &diag));
    try expectDiagnostic(diag, .state_id, 2, 0);
    fixture = Fixture.chain();
    fixture.states[1].segment_id = 0;
    try testing.expectError(error.ZeroSegmentId, Graph.init(fixture.spec(3), &diag));
    try expectDiagnostic(diag, .segment_id, 1, null);
    fixture = Fixture.chain();
    fixture.states[2].segment_id = fixture.states[0].segment_id;
    try testing.expectError(error.DuplicateSegmentId, Graph.init(fixture.spec(3), &diag));
    try expectDiagnostic(diag, .segment_id, 2, 0);
    fixture = Fixture.chain();
    fixture.states[0].segment_id = fixture.states[0].id;
    _ = try Graph.init(fixture.spec(3), null);
}

test "V3 initial state must be explicit and need not be first in storage" {
    var fixture = Fixture.chain();
    var spec = fixture.spec(3);
    var diag: Diagnostic = .{};
    spec.initial_state_id = 0;
    try testing.expectError(error.ZeroInitialStateId, Graph.init(spec, &diag));
    try expectDiagnostic(diag, .initial_state_id, null, null);
    spec.initial_state_id = 999;
    try testing.expectError(error.UnknownInitialStateId, Graph.init(spec, &diag));
    try expectDiagnostic(diag, .initial_state_id, null, null);
    spec.initial_state_id = 12;
    fixture.edges[0] = .{ .id = 50, .from = 12, .to = 11 };
    fixture.edges[1] = .{ .id = 51, .from = 11, .to = 10 };
    const graph = try Graph.init(spec, &diag);
    try expectDiagnostic(diag, .none, null, null);
    try testing.expectEqualSlices(u64, &.{ 12, 11, 10 }, graph.defaultRoute().route.states());
}

test "V3 rejects zero and duplicate edge IDs with exact indexes" {
    var fixture = Fixture.chain();
    var diag: Diagnostic = .{};
    fixture.edges[1].id = 0;
    try testing.expectError(error.ZeroEdgeId, Graph.init(fixture.spec(4), &diag));
    try expectDiagnostic(diag, .edge_id, 1, null);
    fixture.edges[1].id = 1001;
    fixture.edges[2].id = fixture.edges[0].id;
    try testing.expectError(error.DuplicateEdgeId, Graph.init(fixture.spec(4), &diag));
    try expectDiagnostic(diag, .edge_id, 2, 0);
}

test "V3 rejects zero unknown self and duplicate edge endpoints" {
    var fixture = Fixture.chain();
    var diag: Diagnostic = .{};
    fixture.edges[1].from = 0;
    try testing.expectError(error.ZeroEdgeFromStateId, Graph.init(fixture.spec(3), &diag));
    try expectDiagnostic(diag, .edge_from, 1, null);
    fixture.edges[1].from = 999;
    try testing.expectError(error.UnknownEdgeFromStateId, Graph.init(fixture.spec(3), &diag));
    try expectDiagnostic(diag, .edge_from, 1, null);
    fixture.edges[1].from = 11;
    fixture.edges[1].to = 0;
    try testing.expectError(error.ZeroEdgeToStateId, Graph.init(fixture.spec(3), &diag));
    try expectDiagnostic(diag, .edge_to, 1, null);
    fixture.edges[1].to = 999;
    try testing.expectError(error.UnknownEdgeToStateId, Graph.init(fixture.spec(3), &diag));
    try expectDiagnostic(diag, .edge_to, 1, null);
    fixture.edges[1].to = 11;
    try testing.expectError(error.SelfEdge, Graph.init(fixture.spec(3), &diag));
    try expectDiagnostic(diag, .edge_pair, 1, null);
    fixture.edges[1] = .{ .id = 1001, .from = 10, .to = 11 };
    try testing.expectError(error.DuplicateEdgePair, Graph.init(fixture.spec(3), &diag));
    try expectDiagnostic(diag, .edge_pair, 1, 0);
    fixture.edges[1] = .{ .id = 1001, .from = 11, .to = 10 };
    var spec = fixture.spec(2);
    spec.edges = fixture.edges[0..2];
    _ = try Graph.init(spec, null); // Reverse pair is a real second edge, not a duplicate.
}

test "V3 requires directed reachability including isolated cycles" {
    var fixture = Fixture.chain();
    var diag: Diagnostic = .{};
    fixture.edges[1] = .{ .id = 1001, .from = 12, .to = 11 };
    try testing.expectError(error.UnreachableState, Graph.init(fixture.spec(3), &diag));
    try expectDiagnostic(diag, .state_id, 2, null);
    fixture.edges[1] = .{ .id = 1001, .from = 12, .to = 13 };
    fixture.edges[2] = .{ .id = 1002, .from = 13, .to = 12 };
    try testing.expectError(error.UnreachableState, Graph.init(fixture.spec(4), &diag));
    try expectDiagnostic(diag, .state_id, 2, null);
    // Scan order must not affect reachability; this needs multiple passes.
    fixture = Fixture.chain();
    std.mem.reverse(DirectEdge, fixture.edges[0..7]);
    _ = try Graph.init(fixture.spec(8), null);
}

test "V3 branch and sink default route uses minimum stable edge ID not input order" {
    var fixture = Fixture.chain();
    fixture.edges[0] = .{ .id = 90, .from = 10, .to = 12 };
    fixture.edges[1] = .{ .id = 70, .from = 11, .to = 13 };
    fixture.edges[2] = .{ .id = 20, .from = 10, .to = 11 };
    const graph = try Graph.init(fixture.spec(4), null);
    const default = graph.defaultRoute();
    try testing.expectEqualSlices(u64, &.{ 10, 11, 13 }, default.route.states());
    try testing.expectEqualSlices(u64, &.{ 20, 70 }, default.route.edges());
    try testing.expectEqual(.sink, default.stop_reason);
    try testing.expectEqual(@as(usize, 3), default.coverage.graph_edge_count);
    try testing.expectEqual(@as(usize, 2), default.coverage.covered_edge_count);
    try testing.expect(!default.coverage.covers_all_graph_edges);
    try testing.expectEqualSlices(u64, &.{ 20, 70 }, default.coverage.edges());
    const alternate = try graph.route(&.{ 10, 12 }, null);
    try testing.expectEqualSlices(u64, &.{90}, alternate.edges());
    _ = try graph.route(&.{ 10, 11 }, null); // Stop before sink is valid.
    const stationary = try graph.route(&.{10}, null);
    const stationary_coverage = try graph.coverage(&stationary, null);
    try testing.expectEqual(@as(usize, 0), stationary_coverage.covered_edge_count);
    try testing.expect(!stationary_coverage.covers_all_graph_edges);
    std.mem.reverse(DirectEdge, fixture.edges[0..3]);
    const reordered = try Graph.init(fixture.spec(4), null);
    try testing.expectEqualDeep(default, reordered.defaultRoute());
}

test "V3 cycle default stops at eight hops and unique coverage is not hop count" {
    var fixture = Fixture.chain();
    fixture.edges[0] = .{ .id = 2, .from = 10, .to = 11 };
    fixture.edges[1] = .{ .id = 1, .from = 11, .to = 10 };
    fixture.edges[2] = .{ .id = 3, .from = 10, .to = 12 };
    fixture.edges[3] = .{ .id = 4, .from = 12, .to = 13 };
    var spec = fixture.spec(4);
    spec.edges = fixture.edges[0..4];
    const graph = try Graph.init(spec, null);
    const default = graph.defaultRoute();
    try testing.expectEqual(.hop_limit, default.stop_reason);
    try testing.expectEqualSlices(u64, &.{ 10, 11, 10, 11, 10, 11, 10, 11, 10 }, default.route.states());
    try testing.expectEqualSlices(u64, &.{ 2, 1, 2, 1, 2, 1, 2, 1 }, default.route.edges());
    try testing.expectEqualSlices(u64, &.{ 1, 2 }, default.coverage.edges());
    try testing.expect(!default.coverage.covers_all_graph_edges);
    try graph.validateBoundRoute(&default.route, null);
    const explicit = try graph.route(&.{ 10, 11, 10, 12, 13 }, null);
    try testing.expect((try graph.coverage(&explicit, null)).covers_all_graph_edges);
}

test "V3 eight states eight edges cycle supports exact nine-state route" {
    var fixture = Fixture.chain();
    fixture.edges[7] = .{ .id = std.math.maxInt(u64), .from = 17, .to = 10 };
    var spec = fixture.spec(8);
    spec.edges = fixture.edges[0..8];
    const graph = try Graph.init(spec, null);
    const default = graph.defaultRoute();
    try testing.expectEqual(@as(usize, 9), default.route.state_count);
    try testing.expectEqual(@as(usize, 8), default.route.edge_count);
    try testing.expectEqual(.hop_limit, default.stop_reason);
    try testing.expect(default.coverage.covers_all_graph_edges);
    try testing.expectEqual(std.math.maxInt(u64), default.route.edge_ids[7]);
    _ = try graph.route(default.route.states(), null);
}

test "V3 rejects empty long wrong-start zero unknown and nonexistent route hops" {
    const fixture = Fixture.chain();
    const graph = try Graph.init(fixture.spec(4), null);
    var diag: Diagnostic = .{};
    try testing.expectError(error.InvalidRouteStateCount, graph.route(&.{}, &diag));
    try expectDiagnostic(diag, .route_states, null, null);
    try testing.expectError(error.InvalidRouteStateCount, graph.route(&.{ 10, 11, 10, 11, 10, 11, 10, 11, 10, 11 }, &diag));
    try testing.expectError(error.RouteMustStartAtInitial, graph.route(&.{11}, &diag));
    try expectDiagnostic(diag, .route_state_id, 0, null);
    try testing.expectError(error.ZeroRouteStateId, graph.route(&.{ 10, 0 }, &diag));
    try expectDiagnostic(diag, .route_state_id, 1, null);
    try testing.expectError(error.UnknownRouteStateId, graph.route(&.{ 10, 999 }, &diag));
    try expectDiagnostic(diag, .route_state_id, 1, null);
    try testing.expectError(error.MissingRouteEdge, graph.route(&.{ 10, 12 }, &diag));
    try expectDiagnostic(diag, .route_state_id, 1, 0);
    try testing.expectError(error.MissingRouteEdge, graph.route(&.{ 10, 10 }, &diag));
    // Explicit four-state chain is not an implicit legacy four-state ring.
    try testing.expectError(error.MissingRouteEdge, graph.route(&.{ 10, 11, 12, 13, 10 }, &diag));
    try expectDiagnostic(diag, .route_state_id, 4, 3);
    _ = try graph.route(&.{10}, &diag);
    try expectDiagnostic(diag, .none, null, null);
}

test "V3 bound route rejects stale edge and state IDs and malformed counts" {
    var fixture = Fixture.chain();
    const graph = try Graph.init(fixture.spec(3), null);
    const bound = try graph.route(&.{ 10, 11, 12 }, null);
    fixture.edges[0].id = 8000;
    const changed_edge = try Graph.init(fixture.spec(3), null);
    var diag: Diagnostic = .{};
    try testing.expectError(error.RouteEdgeIdMismatch, changed_edge.validateBoundRoute(&bound, &diag));
    try expectDiagnostic(diag, .route_edge_id, 0, null);
    try testing.expectError(error.RouteEdgeIdMismatch, changed_edge.coverage(&bound, null));
    fixture = Fixture.chain();
    fixture.states[1].id = 8000;
    fixture.edges[0].to = 8000;
    fixture.edges[1].from = 8000;
    const changed_state = try Graph.init(fixture.spec(3), null);
    try testing.expectError(error.UnknownRouteStateId, changed_state.validateBoundRoute(&bound, &diag));
    try expectDiagnostic(diag, .route_state_id, 1, null);
    var malformed = bound;
    malformed.edge_count = std.math.maxInt(usize);
    try testing.expectError(error.InvalidRouteEdgeCount, graph.validateBoundRoute(&malformed, &diag));
    try expectDiagnostic(diag, .route_edges, null, null);
    malformed = bound;
    malformed.state_count = 0;
    try testing.expectError(error.InvalidRouteStateCount, graph.validateBoundRoute(&malformed, null));
    malformed.state_count = std.math.maxInt(usize);
    try testing.expectError(error.InvalidRouteStateCount, graph.validateBoundRoute(&malformed, null));
    malformed = bound;
    malformed.edge_ids[0] = 0;
    try testing.expectError(error.RouteEdgeIdMismatch, graph.validateBoundRoute(&malformed, null));
}

test "V3 graph route and semantic snapshot own all inputs" {
    var fixture = Fixture.chain();
    const graph = try Graph.init(fixture.spec(4), null);
    const snapshot = graph.semanticSnapshot();
    var state_ids = [_]u64{ 10, 11, 12, 13 };
    const bound = try graph.route(&state_ids, null);
    fixture.states[0] = .{};
    fixture.edges[0] = .{};
    @memset(&state_ids, 0);
    try testing.expectEqual(@as(u64, 10), graph.states()[0].id);
    try testing.expectEqual(@as(u64, 1000), graph.edges()[0].id);
    try testing.expectEqualSlices(u64, &.{ 10, 11, 12, 13 }, bound.states());
    try testing.expectEqualSlices(u64, &.{ 1000, 1001, 1002 }, bound.edges());
    try testing.expect(snapshot.eql(&graph.semanticSnapshot()));
    const graph_copy = graph;
    try testing.expectEqualDeep(graph, graph_copy);
    try graph_copy.validateBoundRoute(&bound, null);
}

test "V3 semantic snapshot ignores order and catches exact semantic changes" {
    var fixture = Fixture.chain();
    const graph = try Graph.init(fixture.spec(4), null);
    const baseline = graph.semanticSnapshot();
    std.mem.reverse(State, fixture.states[0..4]);
    std.mem.reverse(DirectEdge, fixture.edges[0..3]);
    const reordered = try Graph.init(fixture.spec(4), null);
    try testing.expect(baseline.eql(&reordered.semanticSnapshot()));
    fixture.states[0].track_count = 2;
    const changed_tracks = try Graph.init(fixture.spec(4), null);
    try testing.expect(!baseline.eql(&changed_tracks.semanticSnapshot()));
    fixture.states[0].track_count = 1;
    fixture.states[0].segment_id = std.math.maxInt(u64);
    const changed_segment = try Graph.init(fixture.spec(4), null);
    try testing.expect(!baseline.eql(&changed_segment.semanticSnapshot()));
    fixture = Fixture.chain();
    fixture.edges[0].id = std.math.maxInt(u64);
    const changed_edge = try Graph.init(fixture.spec(4), null);
    try testing.expect(!baseline.eql(&changed_edge.semanticSnapshot()));
    fixture = Fixture.chain();
    fixture.edges[2] = .{ .id = 1002, .from = 10, .to = 13 };
    const changed_pair = try Graph.init(fixture.spec(4), null);
    try testing.expect(!baseline.eql(&changed_pair.semanticSnapshot()));
}

test "V3 supports full nonzero u64 range without treating IDs as indexes" {
    const high = std.math.maxInt(u64);
    const graph = try Graph.init(.{
        .initial_state_id = high,
        .states = &.{ .{ .id = 1, .segment_id = high, .track_count = 4 }, .{ .id = high, .segment_id = 1, .track_count = 4 } },
        .edges = &.{.{ .id = high, .from = high, .to = 1 }},
    }, null);
    const default = graph.defaultRoute();
    try testing.expectEqualSlices(u64, &.{ high, 1 }, default.route.states());
    try testing.expectEqualSlices(u64, &.{high}, default.route.edges());
}

test "V3 exhaustive two through four state graphs match independent reachability and walks" {
    // Exhaust all directed simple graphs in this size range, bounded by eight
    // explicit edges. The oracle uses a queue and adjacency matrix, independent
    // of Graph.init's repeated edge scan. IDs run opposite to input order.
    const fixture = Fixture.chain();
    for (2..5) |count| {
        const pair_count = count * (count - 1);
        const mask_end = @as(usize, 1) << @intCast(pair_count);
        for (1..mask_end) |mask| {
            if (@popCount(mask) > max_edges) continue;
            var edges: [max_edges]DirectEdge = @splat(.{});
            var edge_count: usize = 0;
            var pair_index: usize = 0;
            var adjacency: [4][4]u64 = @splat(@splat(0));
            for (0..count) |from| {
                for (0..count) |to| {
                    if (from == to) continue;
                    if (mask & (@as(usize, 1) << @intCast(pair_index)) != 0) {
                        const id: u64 = 100 - @as(u64, @intCast(pair_index));
                        adjacency[from][to] = id;
                        edges[edge_count] = .{ .id = id, .from = 10 + from, .to = 10 + to };
                        edge_count += 1;
                    }
                    pair_index += 1;
                }
            }
            // Check every possible explicit initial, not just storage index zero.
            for (0..count) |initial| {
                var queue: [4]usize = @splat(0);
                var seen: [4]bool = @splat(false);
                var read: usize = 0;
                var written: usize = 1;
                queue[0] = initial;
                seen[initial] = true;
                while (read < written) : (read += 1) {
                    const from = queue[read];
                    for (0..count) |to| {
                        if (adjacency[from][to] != 0 and !seen[to]) {
                            seen[to] = true;
                            queue[written] = to;
                            written += 1;
                        }
                    }
                }
                const spec: Spec = .{ .initial_state_id = 10 + initial, .states = fixture.states[0..count], .edges = edges[0..edge_count] };
                if (written != count) {
                    try testing.expectError(error.UnreachableState, Graph.init(spec, null));
                    continue;
                }
                const graph = try Graph.init(spec, null);
                const actual = graph.defaultRoute();
                try graph.validateBoundRoute(&actual.route, null);
                var current = initial;
                var hops: usize = 0;
                var covered: [4][4]bool = @splat(@splat(false));
                while (hops < max_route_hops) : (hops += 1) {
                    var next: ?usize = null;
                    for (0..count) |to| {
                        if (adjacency[current][to] != 0 and
                            (next == null or adjacency[current][to] < adjacency[current][next.?])) next = to;
                    }
                    if (next == null) break;
                    try testing.expectEqual(10 + current, actual.route.state_ids[hops]);
                    try testing.expectEqual(adjacency[current][next.?], actual.route.edge_ids[hops]);
                    covered[current][next.?] = true;
                    current = next.?;
                }
                try testing.expectEqual(hops, actual.route.edge_count);
                try testing.expectEqual(10 + current, actual.route.state_ids[hops]);
                var covered_count: usize = 0;
                for (covered) |row| for (row) |used| {
                    if (used) covered_count += 1;
                };
                try testing.expectEqual(covered_count, actual.coverage.covered_edge_count);
                try testing.expectEqual(covered_count == edge_count, actual.coverage.covers_all_graph_edges);
                // Every possible first hop either binds its precise edge ID or
                // rejects it. This includes backwards jumps and self hops.
                for (0..count) |to| {
                    const ids = [_]u64{ 10 + initial, 10 + to };
                    if (adjacency[initial][to] == 0) {
                        try testing.expectError(error.MissingRouteEdge, graph.route(&ids, null));
                    } else {
                        const bound = try graph.route(&ids, null);
                        try testing.expectEqual(adjacency[initial][to], bound.edge_ids[0]);
                    }
                }
            }
        }
    }
}

test "V3 route legality does not stand in for complete graph or revision freshness" {
    var fixture = Fixture.chain();
    const graph = try Graph.init(fixture.spec(4), null);
    const baseline = graph.semanticSnapshot();
    const short_route = try graph.route(&.{ 10, 11 }, null);
    const full_route = try graph.route(&.{ 10, 11, 12, 13 }, null);
    // This edge lies outside the short route, but must still invalidate a future
    // build's outer source revision/custom-route binding.
    fixture.edges[2].id = 8000;
    const unrelated_change = try Graph.init(fixture.spec(4), null);
    try unrelated_change.validateBoundRoute(&short_route, null);
    try testing.expect(!baseline.eql(&unrelated_change.semanticSnapshot()));
    fixture.edges[2] = .{ .id = 1002, .from = 10, .to = 13 };
    const rewired = try Graph.init(fixture.spec(4), null);
    try testing.expectError(error.MissingRouteEdge, rewired.validateBoundRoute(&full_route, null));
    // A cycle remains a valid graph with either initial, but it is a different
    // semantic snapshot and the original route can no longer start there.
    fixture = Fixture.chain();
    fixture.edges[1] = .{ .id = 1001, .from = 11, .to = 10 };
    var spec = fixture.spec(2);
    spec.edges = fixture.edges[0..2];
    const initial_a = try Graph.init(spec, null);
    const route_a = try initial_a.route(&.{ 10, 11 }, null);
    spec.initial_state_id = 11;
    const initial_b = try Graph.init(spec, null);
    try testing.expect(!initial_a.semanticSnapshot().eql(&initial_b.semanticSnapshot()));
    try testing.expectError(error.RouteMustStartAtInitial, initial_b.validateBoundRoute(&route_a, null));
}

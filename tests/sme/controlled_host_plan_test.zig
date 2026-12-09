//! Same finite algorithm as the reviewed Python model. These are synthetic
//! source records and trusted TEST rule edges, not an actual Host tape adapter.
const std = @import("std");
const P = @import("controlled_host_plan.zig");
const t = std.testing;
const Fact = struct { site: P.Site = .trusted_rule_endpoint, edge: P.EdgeKind = .none, value: ?u64 = null, index: u64 = 0, generation: u64 = 0 };
fn operation(comptime n: usize, role: P.Role, op: u64, start: u64, facts: [n]Fact) [n + 2]P.Point {
    var result: [n + 2]P.Point = undefined;
    for (&result, 0..) |*p, i| {
        p.* = .{ .role = role, .seq = start + i, .operation = op, .point = i + 1, .count = n + 2, .kind = if (i == 0) .begin else if (i == n + 1) .end else .checkpoint };
        if (i > 0 and i <= n) {
            const f = facts[i - 1];
            p.site = f.site;
            p.edge = f.edge;
            p.value = f.value;
            p.index = f.index;
            p.generation = f.generation;
        }
    }
    return result;
}
fn pair(site: P.Site, value: u64, index: u64, generation: u64) [2]Fact {
    const claim = site == .worker_claim or site == .stream_close_claim or site == .service_prepare_claim;
    return .{
        .{ .site = site, .edge = .before, .value = if (claim) null else 0, .index = index, .generation = generation },
        .{ .site = site, .edge = .after, .value = value, .index = index, .generation = generation },
    };
}
fn holder(role: P.Role, op: u64, start: u64) [6]P.Point {
    const claim: P.Site = if (role == .control) .stream_close_claim else .worker_claim;
    const idle: P.Site = if (role == .control) .stream_close_idle else .worker_idle;
    return operation(4, role, op, start, pair(claim, 0, 0, 0) ++ pair(idle, 0, 0, 0));
}
fn failed(role: P.Role, op: u64, start: u64) [4]P.Point {
    const claim: P.Site = if (role == .control) .stream_close_claim else .worker_claim;
    return operation(2, role, op, start, pair(claim, 1, 0, 0));
}
fn coord(role: P.Role, seq: u64) P.Coord {
    return .{ .role = role, .seq = seq };
}
fn edge(a: P.Role, x: u64, b: P.Role, y: u64) P.RuleEdge {
    return .{ .source = coord(a, x), .target = coord(b, y), .reason = 1 };
}
fn expectBefore(plan: *const P.Plan, a: P.Coord, b: P.Coord) !void {
    var cursor = try P.cursor.Cursor.init(plan.cursorSource(), try plan.cursorLimits());
    var seen = false;
    var found = false;
    while (try cursor.peek()) |node| {
        const c = coord(node.role, node.seq);
        if (std.meta.eql(c, a)) seen = true;
        if (std.meta.eql(c, b)) {
            try t.expect(seen);
            found = true;
        }
        try cursor.acceptVerified(node);
    }
    try t.expect(found);
}

test "prepare claim belongs to Worker and preserves Service identity" {
    const s = try t.allocator.create(P.Storage);
    defer t.allocator.destroy(s);
    const points = operation(4, .worker, 1, 1, pair(.service_prepare_claim, 0, 3, 9) ++ pair(.service_prepare_idle, 0, 3, 9)) ++ failed(.control, 1, 1);
    const plan = try P.compile(.{ .points = &points }, s, .{});
    try t.expectEqual(P.Family.service_prepare_claim, plan.holders[0].family);
    try t.expectEqual(@as(usize, 1), plan.selected.len);
    try t.expectEqual(@as(u64, 10), (try P.preflight(&plan)).node_count);
}

test "existing lower and next conflicting upper choose the supported holder" {
    const s = try t.allocator.create(P.Storage);
    defer t.allocator.destroy(s);
    const points = holder(.control, 1, 1) ++ holder(.control, 2, 7) ++ failed(.worker, 1, 1);
    const lower = [_]P.RuleEdge{edge(.control, 5, .worker, 2)};
    const second = try P.compile(.{ .points = &points, .edges = &lower }, s, .{});
    try t.expectEqualDeep(coord(.control, 8), second.selected[0].holder_claim_before);
    const upper = [_]P.RuleEdge{edge(.worker, 3, .control, 8)};
    const first = try P.compile(.{ .points = &points, .edges = &upper }, s, .{});
    try t.expectEqualDeep(coord(.control, 2), first.selected[0].holder_claim_before);
}

test "ambiguous and endpoint overlapping real CAS witnesses are unsupported" {
    const s = try t.allocator.create(P.Storage);
    defer t.allocator.destroy(s);
    const ambiguous = holder(.control, 1, 1) ++ holder(.control, 2, 7) ++ failed(.worker, 1, 1);
    try t.expectError(error.UnsupportedWitness, P.compile(.{ .points = &ambiguous }, s, .{}));
    const points = holder(.control, 1, 1) ++ failed(.worker, 1, 1);
    const overlap = [_]P.RuleEdge{edge(.worker, 3, .control, 3)};
    // This may be a legal atomic interleaving. The stronger bracket is missing.
    try t.expectError(error.UnsupportedWitness, P.compile(.{ .points = &points, .edges = &overlap }, s, .{}));
    const no_holder = failed(.worker, 1, 1);
    try t.expectError(error.UnsupportedWitness, P.compile(.{ .points = &no_holder }, s, .{}));
}

test "all successful holders serialize and actual bounds override role priority" {
    const s = try t.allocator.create(P.Storage);
    defer t.allocator.destroy(s);
    const points = holder(.control, 1, 1) ++ holder(.worker, 1, 1);
    const first = try P.compile(.{ .points = &points }, s, .{});
    try expectBefore(&first, coord(.control, 5), coord(.worker, 2));
    try t.expectEqual(@as(usize, 0), first.selected.len);
    const edges = [_]P.RuleEdge{edge(.worker, 5, .control, 2)};
    const second = try P.compile(.{ .points = &points, .edges = &edges }, s, .{});
    try expectBefore(&second, coord(.worker, 5), coord(.control, 2));
}

test "cumulative failed claim constraints cannot create overlapping holders" {
    const s = try t.allocator.create(P.Storage);
    defer t.allocator.destroy(s);
    const points = holder(.control, 1, 1) ++ failed(.control, 2, 7) ++ holder(.worker, 1, 1) ++ failed(.worker, 2, 7);
    try t.expectError(error.UnsupportedWitness, P.compile(.{ .points = &points }, s, .{}));
}

test "missing release and unmatched release are corrupt source" {
    const s = try t.allocator.create(P.Storage);
    defer t.allocator.destroy(s);
    const missing = operation(2, .worker, 1, 1, pair(.worker_claim, 0, 0, 0));
    try t.expectError(error.Corrupt, P.compile(.{ .points = &missing }, s, .{}));
    const orphan = operation(2, .worker, 1, 1, pair(.worker_idle, 0, 0, 0));
    try t.expectError(error.Corrupt, P.compile(.{ .points = &orphan }, s, .{}));
}

test "claim family role bool and failed Worker identity remain canonical" {
    const s = try t.allocator.create(P.Storage);
    defer t.allocator.destroy(s);
    const wrong_role = holder(.render, 1, 1);
    try t.expectError(error.Corrupt, P.compile(.{ .points = &wrong_role }, s, .{}));
    const non_bool = operation(2, .worker, 1, 1, pair(.worker_claim, 2, 0, 0));
    try t.expectError(error.Corrupt, P.compile(.{ .points = &non_bool }, s, .{}));
    const wrong_identity = holder(.control, 1, 1) ++ operation(2, .worker, 1, 1, pair(.worker_claim, 1, 91, 92));
    try t.expectError(error.Corrupt, P.compile(.{ .points = &wrong_identity }, s, .{}));
}

test "holder identity is stable but Worker idle retains completed job generation" {
    const s = try t.allocator.create(P.Storage);
    defer t.allocator.destroy(s);
    const changed = operation(4, .control, 1, 1, pair(.stream_close_claim, 0, 0, 3) ++ pair(.stream_close_idle, 0, 0, 4));
    try t.expectError(error.Corrupt, P.compile(.{ .points = &changed }, s, .{}));
    const valid = operation(4, .worker, 1, 1, pair(.worker_claim, 0, 0, 0) ++ pair(.worker_idle, 0, 0, 42));
    const plan = try P.compile(.{ .points = &valid }, s, .{});
    try t.expectEqual(@as(u64, 42), plan.lanes[2][3].generation);
}

test "before after pair identity and closed operation grammar are checked" {
    const s = try t.allocator.create(P.Storage);
    defer t.allocator.destroy(s);
    var points = holder(.control, 1, 1);
    points[2].index = 1;
    try t.expectError(error.Corrupt, P.compile(.{ .points = &points }, s, .{}));
    points = holder(.control, 1, 1);
    points[4].edge = .before;
    try t.expectError(error.Corrupt, P.compile(.{ .points = &points }, s, .{}));
    points = holder(.control, 1, 1);
    points[5].kind = .checkpoint;
    try t.expectError(error.Corrupt, P.compile(.{ .points = &points }, s, .{}));
    points = holder(.control, 1, 1);
    points[3].seq = 3;
    try t.expectError(error.Corrupt, P.compile(.{ .points = &points }, s, .{}));
}

test "prefix lower and next conflict upper cannot reverse actual role reads" {
    const s = try t.allocator.create(P.Storage);
    defer t.allocator.destroy(s);
    const points = operation(2, .control, 1, 1, .{ .{}, .{} }) ++ operation(2, .render, 1, 1, .{ .{}, .{} });
    const edges = [_]P.RuleEdge{ edge(.render, 3, .control, 2), edge(.control, 3, .render, 3) };
    try t.expectError(error.Corrupt, P.compile(.{ .points = &points, .edges = &edges }, s, .{}));
}

test "actual false Park poll and later ACK stay separate checkpoint endpoints" {
    const s = try t.allocator.create(P.Storage);
    defer t.allocator.destroy(s);
    const points = operation(3, .control, 1, 1, .{ .{}, .{}, .{} }) ++ operation(1, .worker, 1, 1, .{.{}}) ++ operation(1, .worker, 2, 4, .{.{}});
    const edges = [_]P.RuleEdge{ edge(.control, 2, .worker, 5), edge(.worker, 5, .control, 3) };
    const plan = try P.compile(.{ .points = &points, .edges = &edges }, s, .{});
    try expectBefore(&plan, coord(.control, 2), coord(.worker, 5));
    try expectBefore(&plan, coord(.worker, 5), coord(.control, 3));
}

test "native C R W and wire C W R convert both identities and vectors" {
    const s = try t.allocator.create(P.Storage);
    defer t.allocator.destroy(s);
    const points = operation(1, .control, 1, 1, .{.{}}) ++ operation(1, .render, 1, 1, .{.{}}) ++ operation(1, .worker, 1, 1, .{.{}});
    const edges = [_]P.RuleEdge{ edge(.worker, 2, .control, 2), edge(.render, 1, .control, 2) };
    const plan = try P.compile(.{ .points = &points, .edges = &edges }, s, .{});
    const row = try plan.wireNode(coord(.control, 2));
    try t.expectEqual([3]u64{ 0, 2, 1 }, row.required);
    try t.expectEqual([3]u64{ 0, 1, 2 }, P.fromWireRequired(row.required));
    try t.expectEqual(P.Role.worker, try P.fromWireRole(1));
    try t.expectEqual(@as(u8, 2), P.toWireRole(.render));
    try t.expectError(error.Corrupt, P.fromWireRole(3));
}

test "dependency self future absent role overflow and length reject" {
    const s = try t.allocator.create(P.Storage);
    defer t.allocator.destroy(s);
    const points = operation(1, .control, 1, 1, .{.{}});
    var plan = try P.compile(.{ .points = &points }, s, .{});
    const bad = [_][3]u64{ .{ std.math.maxInt(u64), 0, 0 }, .{ 0, 1, 0 }, .{ 1, 0, 0 } };
    for (bad) |vector| {
        s.required[0] = vector;
        try t.expectError(error.Corrupt, P.preflight(&plan));
    }
    s.required[0] = .{ 0, 0, 0 };
    plan.required[0] = plan.required[0][0..2];
    try t.expectError(error.Corrupt, P.preflight(&plan));
}

test "nodes edges holders failures candidates and work bounds fail closed" {
    const s = try t.allocator.create(P.Storage);
    defer t.allocator.destroy(s);
    const points = holder(.control, 1, 1);
    const limits = [_]P.Limits{ .{ .nodes = 1 }, .{ .holders = 0 }, .{ .candidates = 0 }, .{ .steps = 1 }, .{ .nodes = P.MAX_NODES + 1 } };
    for (limits) |limit| try t.expectError(error.Exhausted, P.compile(.{ .points = &points }, s, limit));
    const with_failed = points ++ failed(.worker, 1, 1);
    try t.expectError(error.Exhausted, P.compile(.{ .points = &with_failed }, s, .{ .failures = 0 }));
    const edges = [_]P.RuleEdge{edge(.control, 1, .control, 2)};
    try t.expectError(error.Exhausted, P.compile(.{ .points = &points, .edges = &edges }, s, .{ .edges = 0 }));
}

test "two individually valid additions can jointly close a cycle" {
    const s = try t.allocator.create(P.Storage);
    defer t.allocator.destroy(s);
    const points = operation(1, .control, 1, 1, .{.{}}) ++ operation(1, .worker, 1, 1, .{.{}});
    var builder = try P.Builder.init(.{ .points = &points }, s, .{});
    const edges = [_]P.Edge{ .{ .source = coord(.control, 2), .target = coord(.worker, 2) }, .{ .source = coord(.worker, 2), .target = coord(.control, 2) } };
    try t.expect(try builder.trial(edges[0..1]));
    try t.expect(try builder.trial(edges[1..2]));
    try t.expect(!try builder.trial(&edges));
}

test "three prefix ancestry carries transitive cross role constraints" {
    const s = try t.allocator.create(P.Storage);
    defer t.allocator.destroy(s);
    const points = operation(1, .control, 1, 1, .{.{}}) ++ operation(1, .render, 1, 1, .{.{}}) ++ operation(1, .worker, 1, 1, .{.{}});
    const edges = [_]P.RuleEdge{ edge(.worker, 2, .render, 2), edge(.render, 2, .control, 2) };
    var builder = try P.Builder.init(.{ .points = &points, .edges = &edges }, s, .{});
    try t.expect(try builder.reaches(coord(.worker, 2), coord(.control, 2)));
    const reversed = [_]P.Edge{.{ .source = coord(.control, 2), .target = coord(.worker, 2) }};
    try t.expect(!try builder.trial(&reversed));
}

test "four hundred prior Worker holders avoid per candidate graph copies" {
    const s = try t.allocator.create(P.Storage);
    defer t.allocator.destroy(s);
    const points = try t.allocator.alloc(P.Point, 2406);
    defer t.allocator.free(points);
    @memcpy(points[0..6], &holder(.control, 1, 1));
    for (0..400) |i| @memcpy(points[6 + i * 6 ..][0..6], &holder(.worker, i + 1, i * 6 + 1));
    const edges = [_]P.RuleEdge{edge(.worker, 2400, .control, 2)};
    const plan = try P.compile(.{ .points = points, .edges = &edges }, s, .{});
    try t.expectEqual(@as(usize, 401), plan.holders.len);
    try t.expectEqual(@as(u64, 2406), (try P.preflight(&plan)).node_count);
    try t.expect(plan.metrics.steps < 150_000);
    std.debug.print("controlled-host-plan subset nodes={d} holders={d} candidates={d} steps={d} rebuilds={d} storage_bytes={d} source_bytes={d}\n", .{ plan.metrics.nodes, plan.metrics.holders, plan.metrics.candidates, plan.metrics.steps, plan.metrics.rebuilds, plan.metrics.storage_bytes, plan.metrics.source_bytes });
}

test "lane values selection and holder metadata cannot bypass source rederivation" {
    const s = try t.allocator.create(P.Storage);
    defer t.allocator.destroy(s);
    const scratch = try t.allocator.create(P.Storage);
    defer t.allocator.destroy(scratch);
    const points = holder(.control, 1, 1) ++ failed(.worker, 1, 1);
    const source = P.Source{ .points = &points };
    const plan = try P.compile(source, s, .{});
    s.points[1].index = 1;
    _ = try P.preflight(&plan);
    try t.expectError(error.Corrupt, P.admit(source, &plan, scratch, .{}));
    s.points[1].index = 0;
    s.selected[0].holder_claim_before.seq = 3;
    try t.expectError(error.Corrupt, P.admit(source, &plan, scratch, .{}));
    s.selected[0].holder_claim_before.seq = 2;
    s.holders[0].idle_before.seq = 5;
    try t.expectError(error.Corrupt, P.admit(source, &plan, scratch, .{}));
}

test "source version rule length digest and test edge reasons are bound" {
    const s = try t.allocator.create(P.Storage);
    defer t.allocator.destroy(s);
    const scratch = try t.allocator.create(P.Storage);
    defer t.allocator.destroy(scratch);
    const points = holder(.control, 1, 1) ++ failed(.worker, 1, 1);
    const source = P.Source{ .points = &points };
    const original = try P.compile(source, s, .{});
    var mutant = original;
    mutant.version += 1;
    try t.expectError(error.Corrupt, P.admit(source, &mutant, scratch, .{}));
    mutant = original;
    mutant.rules = "other";
    try t.expectError(error.Corrupt, P.admit(source, &mutant, scratch, .{}));
    mutant = original;
    mutant.source_length += 1;
    try t.expectError(error.Corrupt, P.admit(source, &mutant, scratch, .{}));
    mutant = original;
    mutant.source_digest[0] ^= 1;
    try t.expectError(error.Corrupt, P.admit(source, &mutant, scratch, .{}));
    const edge1 = [_]P.RuleEdge{edge(.control, 1, .control, 2)};
    var edge2 = edge1;
    edge2[0].reason += 1;
    const bound = try P.compile(.{ .points = &points, .edges = &edge1 }, s, .{});
    try t.expectError(error.Corrupt, P.admit(.{ .points = &points, .edges = &edge2 }, &bound, scratch, .{}));
}

test "resealed source hash never replaces failed holder semantic derivation" {
    const s = try t.allocator.create(P.Storage);
    defer t.allocator.destroy(s);
    const scratch = try t.allocator.create(P.Storage);
    defer t.allocator.destroy(scratch);
    const points = holder(.control, 1, 1) ++ failed(.worker, 1, 1);
    var plan = try P.compile(.{ .points = &points }, s, .{});
    const edges = [_]P.RuleEdge{edge(.worker, 3, .control, 3)};
    const changed = P.Source{ .points = &points, .edges = &edges };
    const rebinding = try P.Builder.init(changed, scratch, .{});
    plan.source_length = rebinding.binding.length;
    plan.source_digest = rebinding.binding.digest;
    try t.expectError(error.UnsupportedWitness, P.admit(changed, &plan, scratch, .{}));
}

test "canonical source order ignores collector drain arrival while binding all values" {
    const s = try t.allocator.create(P.Storage);
    defer t.allocator.destroy(s);
    const scratch = try t.allocator.create(P.Storage);
    defer t.allocator.destroy(scratch);
    const points = holder(.control, 1, 1) ++ failed(.worker, 1, 1);
    var reversed = points;
    std.mem.reverse(P.Point, &reversed);
    const plan = try P.compile(.{ .points = &points }, s, .{});
    const same = try P.admit(.{ .points = &reversed }, &plan, scratch, .{});
    try t.expectEqualSlices(u8, &plan.source_digest, &same.source_digest);
    try t.expectEqual(plan.source_length, same.source_length);
}

test "unimplemented reached semantic families and Host complete claims reject" {
    const s = try t.allocator.create(P.Storage);
    defer t.allocator.destroy(s);
    var points = operation(1, .control, 1, 1, .{.{}});
    try t.expectError(error.UnsupportedCoverage, P.compile(.{ .points = &points, .coverage = .host_complete }, s, .{}));
    points[1].site = .unknown;
    try t.expectError(error.UnsupportedSemanticFamily, P.compile(.{ .points = &points }, s, .{}));
}

test "scratch cannot alias original source or proposed borrowed storage" {
    const s = try t.allocator.create(P.Storage);
    defer t.allocator.destroy(s);
    const points = holder(.control, 1, 1);
    const plan = try P.compile(.{ .points = &points }, s, .{});
    try t.expectError(error.Corrupt, P.admit(.{ .points = &points }, &plan, s, .{}));
    try t.expectError(error.Corrupt, P.compile(.{ .points = plan.lanes[0] }, s, .{}));
}

// Synthetic demonstration of the read-rule prerequisite. This is deliberately
// not a native publication decoder and supplies no Host coverage. Equal values
// may coalesce only as one contiguous run; A B A has TWO candidates.
const Run = struct { first: usize, end: usize };
fn equalRuns(values: []const u64, expected: u64, out: []Run) P.Error!usize {
    if (values.len > P.MAX_NODES) return error.Exhausted;
    var count: usize = 0;
    var i: usize = 0;
    while (i < values.len) {
        const start = i;
        const value = values[i];
        while (i < values.len and values[i] == value) : (i += 1) {}
        if (value != expected) continue;
        if (count == out.len) return error.Exhausted;
        out[count] = .{ .first = start, .end = i };
        count += 1;
    }
    return count;
}

test "equal value intervals remain contiguous across ABA and require a witness" {
    var runs: [3]Run = undefined;
    const values = [_]u64{ 7, 7, 9, 7 };
    const n = try equalRuns(&values, 7, &runs);
    try t.expectEqual(@as(usize, 2), n);
    try t.expectEqualDeep(Run{ .first = 0, .end = 2 }, runs[0]);
    try t.expectEqualDeep(Run{ .first = 3, .end = 4 }, runs[1]);
    const s = try t.allocator.create(P.Storage);
    defer t.allocator.destroy(s);
    const points = operation(2, .control, 1, 1, .{ .{}, .{} }) ++ operation(4, .render, 1, 1, .{ .{ .value = 7 }, .{ .value = 7 }, .{ .value = 9 }, .{ .value = 7 } });
    var builder = try P.Builder.init(.{ .points = &points }, s, .{});
    const first = [_]P.Edge{ .{ .source = coord(.render, 2), .target = coord(.control, 2) }, .{ .source = coord(.control, 3), .target = coord(.render, 4) } };
    // The final interval's missing upper is justified ONLY by this synthetic
    // closed source tail; a native consumer must establish the genuine tail.
    const second = [_]P.Edge{.{ .source = coord(.render, 5), .target = coord(.control, 2) }};
    try t.expect(try builder.trial(&first));
    try t.expect(try builder.trial(&second)); // two candidates => unsupported
    const actual_after_b = [_]P.Edge{.{ .source = coord(.render, 4), .target = coord(.control, 2) }};
    try builder.commit(&actual_after_b);
    try t.expect(!try builder.trial(&first));
    try t.expect(try builder.trial(&second));
    try builder.commit(&second);
    const plan = try builder.finish();
    try expectBefore(&plan, coord(.render, 5), coord(.control, 2));
    // No claim that manually added TEST rules can pass source-bound admission.
}

test "admission rejects a proposed Plan header resident inside scratch" {
    const s = try t.allocator.create(P.Storage);
    defer t.allocator.destroy(s);
    const scratch = try t.allocator.create(P.Storage);
    defer t.allocator.destroy(scratch);
    const points = holder(.control, 1, 1);
    const source = P.Source{ .points = &points };
    const plan = try P.compile(source, s, .{});
    // Every borrowed slice points to s, but the header itself aliases scratch.
    const alias: *P.Plan = @ptrCast(@alignCast(&scratch.points[0]));
    alias.* = plan;
    try t.expectError(error.Corrupt, P.admit(source, alias, scratch, .{}));
    try t.expectEqualDeep(plan, alias.*);
}

test "canonical source total accepts exactly two MiB and rejects one byte more" {
    const s = try t.allocator.create(P.Storage);
    defer t.allocator.destroy(s);
    const scratch = try t.allocator.create(P.Storage);
    defer t.allocator.destroy(scratch);
    // Compute fixed grammar overhead from the real canonical encoder, then
    // vary only the original identity bytes. No production bound is changed.
    const empty = try P.compile(.{ .points = &.{}, .identity = "" }, s, .{});
    const identity_bytes = P.MAX_SOURCE_BYTES - @as(usize, @intCast(empty.source_length));
    const bytes = try t.allocator.alloc(u8, identity_bytes + 1);
    defer t.allocator.free(bytes);
    @memset(bytes, 'x');
    const source = P.Source{ .points = &.{}, .identity = bytes[0..identity_bytes] };
    const exact = try P.compile(source, s, .{});
    try t.expectEqual(@as(u64, P.MAX_SOURCE_BYTES), exact.source_length);
    _ = try P.admit(source, &exact, scratch, .{});
    // Identity alone is still below the limit. Only canonical total is over.
    try t.expect(bytes.len < P.MAX_SOURCE_BYTES);
    try t.expectError(error.Exhausted, P.compile(.{ .points = &.{}, .identity = bytes }, scratch, .{}));
}

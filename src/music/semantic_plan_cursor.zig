//! Fixed-storage semantic-plan validation and execution bookkeeping.
//! The source must be immutable and contain every authentic semantic edge.
//! `peek` is only scheduling advice. Only call `acceptVerified` AFTER independently
//! verifying that the exact node's required effects completed successfully.
const std = @import("std");

pub const Role = enum(u2) { control, render, worker };
pub const Kind = enum { begin, checkpoint, end };
pub const roles = [_]Role{ .control, .render, .worker };

pub const Node = struct {
    role: Role,
    seq: u64,
    operation: u64,
    point: u64,
    kind: Kind,
    /// Complete operation point count, including begin/end, known after upstream
    /// offline event matching; repeated on every node, not predicted at runtime.
    operation_point_count: u64,
    /// Maximum required, already-verified sequence number in each role; zero means none.
    required: [3]u64 = .{ 0, 0, 0 },
};

pub const Limits = struct {
    role_node_counts: [3]u64,
    max_nodes_per_operation: u64,
    max_source_reads: u64,
};

pub const Source = struct {
    context: *anyopaque,
    /// Return the requested node, or null for EOF. Successful traversal requests
    /// exactly 1..count and one EOF at count+1 per role. No retries or speculative reads.
    read: *const fn (*anyopaque, Role, u64) anyerror!?Node,
};

const Grammar = struct {
    operation: u64 = 0,
    point: u64 = 0,
    operation_point_count: u64 = 0,
    open: bool = false,
};

pub const Cursor = struct {
    source: Source,
    limits: Limits,
    heads: [3]?Node = .{ null, null, null },
    verified: [3]u64 = .{ 0, 0, 0 },
    grammar: [3]Grammar = .{ .{}, .{}, .{} },
    source_reads: u64 = 0,
    failure: ?anyerror = null,

    /// All count/budget arithmetic is checked BEFORE the first source call.
    pub fn init(source: Source, limits: Limits) anyerror!Cursor {
        try checkLimits(limits);
        var cursor = Cursor{ .source = source, .limits = limits };
        for (roles) |role| try cursor.load(role);
        return cursor;
    }

    /// No source calls. Readiness does not certify execution or authorize effects.
    pub fn ready(self: *const Cursor, role: Role) anyerror!bool {
        if (self.failure) |err| return err;
        const head = self.heads[index(role)] orelse return false;
        return self.dependenciesVerified(head);
    }

    /// Returns an owned value, without source calls. NOT permission to execute:
    /// semantic completeness, effect authorization and verification belong upstream.
    pub fn peek(self: *const Cursor) anyerror!?Node {
        if (self.failure) |err| return err;
        var remaining = false;
        for (roles) |role| {
            if (self.heads[index(role)]) |head| {
                remaining = true;
                if (self.dependenciesVerified(head)) return head;
            }
        }
        if (remaining) return error.Cycle;
        return null;
    }

    /// Caller attests successful independent verification of this exact node.
    /// Wrong/early acceptance changes nothing. Once accepted, only its role's
    /// frontier advances. A subsequent source/validation failure is sticky;
    /// the accepted frontier is retained because the effect cannot be undone here.
    pub fn acceptVerified(self: *Cursor, node: Node) anyerror!void {
        if (self.failure) |err| return err;
        const r = index(node.role);
        const head = self.heads[r] orelse return error.NodeMismatch;
        if (!std.meta.eql(head, node)) return error.NodeMismatch;
        if (!self.dependenciesVerified(head)) return error.DependenciesUnverified;
        self.verified[r] = head.seq;
        self.heads[r] = null;
        self.load(node.role) catch |err| {
            self.failure = err;
            return err;
        };
    }

    fn dependenciesVerified(self: *const Cursor, node: Node) bool {
        for (node.required, self.verified) |required, verified| {
            if (required > verified) return false;
        }
        return true;
    }

    fn load(self: *Cursor, role: Role) anyerror!void {
        const r = index(role);
        const seq = try increment(self.verified[r]);
        // This guard is defensive: init's checked counts+3 budget already suffices.
        if (self.source_reads >= self.limits.max_source_reads) return error.SourceReadBudget;
        self.source_reads = try increment(self.source_reads);
        const maybe_node = try self.source.read(self.source.context, role, seq);
        if (seq > self.limits.role_node_counts[r]) {
            if (maybe_node != null) return error.ExtraNode;
            if (self.grammar[r].open) return error.UnclosedOperation;
            return;
        }
        const node = maybe_node orelse return error.Truncated;
        if (node.role != role) return error.RoleMismatch;
        if (node.seq != seq) return error.SequenceMismatch;
        for (node.required, self.limits.role_node_counts, 0..) |required, count, predecessor_role| {
            if (required > count) return error.DependencyOutOfRange;
            if (predecessor_role == r and required >= seq) return error.SelfOrFutureDependency;
        }
        if (node.operation_point_count < 2 or node.operation_point_count > self.limits.max_nodes_per_operation)
            return error.OperationSize;
        const previous = self.grammar[r];
        if (!previous.open) {
            if (node.operation != try increment(previous.operation)) return error.OperationOrdinal;
            if (node.point != 1) return error.PointOrdinal;
            if (node.kind != .begin) return error.KindGrammar;
        } else {
            if (node.operation != previous.operation) return error.OperationOrdinal;
            if (node.point != try increment(previous.point)) return error.PointOrdinal;
            if (node.operation_point_count != previous.operation_point_count) return error.OperationPointCountMismatch;
            if (node.point > node.operation_point_count) return error.PointOrdinal;
            const expected_kind: Kind = if (node.point == node.operation_point_count) .end else .checkpoint;
            if (node.kind != expected_kind) return error.KindGrammar;
        }
        self.grammar[r] = .{
            .operation = node.operation,
            .point = node.point,
            .operation_point_count = node.operation_point_count,
            .open = node.kind != .end,
        };
        self.heads[r] = node;
    }
};

/// Validation facts only. This type contains no executed/verified frontier.
pub const Validation = struct { node_count: u64, source_reads: u64 };

/// A separate, local simulated traversal. It performs no effects and grants no
/// execution authority. Execution must use a new cursor over the identical,
/// immutable source/bindings, with independent successful effect verification.
pub fn preflight(source: Source, limits: Limits) anyerror!Validation {
    var simulated = try Cursor.init(source, limits);
    var count: u64 = 0;
    while (try simulated.peek()) |node| {
        try simulated.acceptVerified(node);
        count = try increment(count);
    }
    return .{ .node_count = count, .source_reads = simulated.source_reads };
}

fn index(role: Role) usize {
    return @intFromEnum(role);
}

fn increment(value: u64) !u64 {
    const result = @addWithOverflow(value, 1);
    if (result[1] != 0) return error.CountOverflow;
    return result[0];
}

fn checkLimits(limits: Limits) !void {
    var required_reads: u64 = 3; // One mandatory EOF probe for each role.
    for (limits.role_node_counts) |count| {
        const sum = @addWithOverflow(required_reads, count);
        if (sum[1] != 0) return error.CountOverflow;
        required_reads = sum[0];
        if (count != 0 and limits.max_nodes_per_operation < 2) return error.OperationSize;
    }
    if (required_reads > limits.max_source_reads) return error.SourceReadBudget;
}

// Every fixture generates nodes on demand with constant storage. No allocation,
// operation arrays, trace arrays, or accumulated node history are used.
const Fixture = struct {
    counts: [3]u64,
    calls: [3]u64 = .{ 0, 0, 0 },
    mode: Mode = .normal,

    const Mode = enum {
        normal,
        future_peer,
        old_predecessor,
        cycle,
        truncate,
        wrong_role,
        wrong_sequence,
        wrong_operation,
        skipped_operation,
        wrong_point,
        wrapped_point,
        wrapped_operation,
        wrong_begin,
        early_end,
        late_end,
        changing_endpoint,
        undersized_operation,
        oversized_operation,
        self_dependency,
        future_own_dependency,
        impossible_peer,
        fail_after_effect,
        variable_operations,
        both_peers,
        prefix_cycle,
        fail_at_eof,
        fail_initial,
    };

    fn source(self: *Fixture) Source {
        return .{ .context = self, .read = read };
    }

    fn read(context: *anyopaque, role: Role, seq: u64) anyerror!?Node {
        const self: *Fixture = @ptrCast(@alignCast(context));
        const r = index(role);
        self.calls[r] += 1;
        if (seq != self.calls[r]) return error.RepeatedOrSkippedSourceRequest;
        if (self.mode == .fail_initial) return error.InjectedInitialSourceFailure;
        if (self.mode == .fail_at_eof and role == .control and seq > self.counts[r])
            return error.InjectedEofSourceFailure;
        if (role == .control and seq == 2) {
            if (self.mode == .truncate) return null;
            if (self.mode == .fail_after_effect) return error.InjectedSourceFailure;
        }
        if (seq > self.counts[r]) return null;
        const point = (seq - 1) % 3 + 1;
        var node = Node{
            .role = role,
            .seq = seq,
            .operation = (seq - 1) / 3 + 1,
            .point = point,
            .kind = if (point == 1) .begin else if (point == 3) .end else .checkpoint,
            .operation_point_count = 3,
        };
        if (self.mode == .cycle and seq == 1) node.required[(r + 1) % 3] = 1;
        if (self.mode == .prefix_cycle and seq == 2) node.required[(r + 1) % 3] = 2;
        if (role != .control) return node;
        if (self.mode == .variable_operations) {
            node.operation = if (seq <= 2) 1 else 2;
            node.point = if (seq <= 2) seq else seq - 2;
            node.operation_point_count = if (seq <= 2) 2 else 4;
            node.kind = if (node.point == 1) .begin else if (node.point == node.operation_point_count) .end else .checkpoint;
        }
        if (seq == 1) switch (self.mode) {
            .future_peer => node.required[2] = 6,
            .both_peers => node.required = .{ 0, 1, 1 },
            .old_predecessor => node.required[2] = 9000,
            .wrong_role => node.role = .render,
            .wrong_sequence => node.seq = 2,
            .wrong_operation => node.operation = 0,
            .wrong_point => node.point = 0,
            .wrapped_point => node.point = std.math.maxInt(u64),
            .wrapped_operation => node.operation = std.math.maxInt(u64),
            .wrong_begin => node.kind = .checkpoint,
            .undersized_operation => node.operation_point_count = 1,
            .oversized_operation => node.operation_point_count = 4,
            .self_dependency => node.required[0] = 1,
            .future_own_dependency => node.required[0] = 2,
            .impossible_peer => node.required[1] = 1,
            else => {},
        };
        if (seq == 2) switch (self.mode) {
            .old_predecessor => node.required[2] = 1,
            .early_end => node.kind = .end,
            .changing_endpoint => node.operation_point_count = 4,
            else => {},
        };
        if (seq == 3 and self.mode == .late_end) node.kind = .checkpoint;
        if (seq == 4 and self.mode == .skipped_operation) node.operation = 3;
        return node;
    }
};

fn testLimits(counts: [3]u64) Limits {
    return .{ .role_node_counts = counts, .max_nodes_per_operation = 3, .max_source_reads = counts[0] + counts[1] + counts[2] + 3 };
}

fn finish(cursor: *Cursor) !void {
    while (try cursor.peek()) |node| try cursor.acceptVerified(node);
}

test "more than 12290 generated nodes use fixed storage and exact source reads" {
    var fixture = Fixture{ .counts = .{ 15000, 3, 3 } };
    const validation = try preflight(fixture.source(), testLimits(fixture.counts));
    try std.testing.expectEqual(@as(u64, 15006), validation.node_count);
    try std.testing.expectEqual(@as(u64, 15009), validation.source_reads);
    try std.testing.expectEqual([3]u64{ 15001, 4, 4 }, fixture.calls);
    try std.testing.expect(@sizeOf(Cursor) < 2048);
    try std.testing.expect(!@hasField(Validation, "verified"));
}

test "empty roles each receive exactly one EOF probe" {
    var fixture = Fixture{ .counts = .{ 0, 0, 0 } };
    const validation = try preflight(fixture.source(), testLimits(fixture.counts));
    try std.testing.expectEqual(@as(u64, 0), validation.node_count);
    try std.testing.expectEqual([3]u64{ 1, 1, 1 }, fixture.calls);
}

test "future peer operation waits for actual verification and preflight grants none" {
    var validation_fixture = Fixture{ .counts = .{ 3, 3, 6 }, .mode = .future_peer };
    _ = try preflight(validation_fixture.source(), testLimits(validation_fixture.counts));
    var fixture = Fixture{ .counts = validation_fixture.counts, .mode = .future_peer };
    var cursor = try Cursor.init(fixture.source(), testLimits(fixture.counts));
    try std.testing.expectEqual([3]u64{ 0, 0, 0 }, cursor.verified);
    try std.testing.expect(!(try cursor.ready(.control)));
    try std.testing.expectError(error.DependenciesUnverified, cursor.acceptVerified(cursor.heads[0].?));
    try std.testing.expectEqual([3]u64{ 0, 0, 0 }, cursor.verified);
    try std.testing.expectEqual([3]u64{ 1, 1, 1 }, fixture.calls);
    while (cursor.verified[2] < 6) {
        const node = (try cursor.peek()).?;
        try std.testing.expect(node.role != .control);
        try cursor.acceptVerified(node);
    }
    try std.testing.expect(try cursor.ready(.control));
    try finish(&cursor);
}

test "discarded older-window predecessor is satisfied by monotone frontier" {
    var fixture = Fixture{ .counts = .{ 3, 0, 15000 }, .mode = .old_predecessor };
    var cursor = try Cursor.init(fixture.source(), testLimits(fixture.counts));
    while (cursor.verified[2] < 9000) try cursor.acceptVerified((try cursor.peek()).?);
    try cursor.acceptVerified((try cursor.peek()).?);
    const old_dependency = (try cursor.peek()).?;
    try std.testing.expectEqual(Role.control, old_dependency.role);
    try std.testing.expectEqual(@as(u64, 1), old_dependency.required[2]);
    try std.testing.expectEqual(@as(u64, 9000), cursor.verified[2]);
    try std.testing.expect(try cursor.ready(.control));
    try cursor.acceptVerified(old_dependency);
    try finish(&cursor);
}

test "three-role cycle is rejected with no speculative source reads" {
    var fixture = Fixture{ .counts = .{ 3, 3, 3 }, .mode = .cycle };
    const cursor = try Cursor.init(fixture.source(), testLimits(fixture.counts));
    try std.testing.expectError(error.Cycle, cursor.peek());
    try std.testing.expectEqual([3]u64{ 1, 1, 1 }, fixture.calls);
    var other = Fixture{ .counts = fixture.counts, .mode = .cycle };
    try std.testing.expectError(error.Cycle, preflight(other.source(), testLimits(other.counts)));
}

test "repeated peek and ready perform no reads or frontier advancement" {
    var fixture = Fixture{ .counts = .{ 3, 3, 3 } };
    const cursor = try Cursor.init(fixture.source(), testLimits(fixture.counts));
    const first = (try cursor.peek()).?;
    for (0..1000) |_| {
        try std.testing.expectEqualDeep(first, (try cursor.peek()).?);
        for (roles) |role| try std.testing.expect(try cursor.ready(role));
    }
    try std.testing.expectEqual([3]u64{ 1, 1, 1 }, fixture.calls);
    try std.testing.expectEqual([3]u64{ 0, 0, 0 }, cursor.verified);
}

test "acceptance compares every node field and cannot be replayed" {
    var fixture = Fixture{ .counts = .{ 3, 3, 3 } };
    var cursor = try Cursor.init(fixture.source(), testLimits(fixture.counts));
    const first = (try cursor.peek()).?;
    inline for (std.meta.fields(Node)) |field| {
        var wrong = first;
        if (comptime std.mem.eql(u8, field.name, "role")) {
            wrong.role = .render;
            // Also distinguish this from the actual render head.
            wrong.seq = 2;
        } else if (comptime std.mem.eql(u8, field.name, "kind")) {
            wrong.kind = .end;
        } else if (comptime std.mem.eql(u8, field.name, "required")) {
            wrong.required[2] = 1;
        } else {
            @field(wrong, field.name) += 1;
        }
        try std.testing.expectError(error.NodeMismatch, cursor.acceptVerified(wrong));
    }
    try std.testing.expectEqual([3]u64{ 1, 1, 1 }, fixture.calls);
    try cursor.acceptVerified(first);
    try std.testing.expectEqual([3]u64{ 1, 0, 0 }, cursor.verified);
    try std.testing.expectEqual([3]u64{ 2, 1, 1 }, fixture.calls);
    try std.testing.expectError(error.NodeMismatch, cursor.acceptVerified(first));
}

test "post-effect source failure is sticky and preserves only accepted frontier" {
    var fixture = Fixture{ .counts = .{ 3, 3, 3 }, .mode = .fail_after_effect };
    var cursor = try Cursor.init(fixture.source(), testLimits(fixture.counts));
    const first = (try cursor.peek()).?;
    try std.testing.expectError(error.InjectedSourceFailure, cursor.acceptVerified(first));
    try std.testing.expectEqual([3]u64{ 1, 0, 0 }, cursor.verified);
    const calls = fixture.calls;
    try std.testing.expectError(error.InjectedSourceFailure, cursor.peek());
    try std.testing.expectError(error.InjectedSourceFailure, cursor.ready(.render));
    try std.testing.expectError(error.InjectedSourceFailure, cursor.acceptVerified(cursor.heads[1].?));
    try std.testing.expectEqual(calls, fixture.calls);
}

test "truncation extra nodes declared counts and unclosed operation" {
    var missing = Fixture{ .counts = .{ 3, 0, 0 }, .mode = .truncate };
    try std.testing.expectError(error.Truncated, preflight(missing.source(), testLimits(missing.counts)));
    var extra = Fixture{ .counts = .{ 6, 0, 0 } };
    try std.testing.expectError(error.ExtraNode, preflight(extra.source(), testLimits(.{ 3, 0, 0 })));
    var count = Fixture{ .counts = .{ 3, 0, 0 } };
    try std.testing.expectError(error.Truncated, preflight(count.source(), testLimits(.{ 6, 0, 0 })));
    var open = Fixture{ .counts = .{ 2, 0, 0 } };
    try std.testing.expectError(error.UnclosedOperation, preflight(open.source(), testLimits(open.counts)));
    var unexpected = Fixture{ .counts = .{ 3, 0, 0 } };
    try std.testing.expectError(error.ExtraNode, Cursor.init(unexpected.source(), testLimits(.{ 0, 0, 0 })));
}

test "role sequence operation point endpoint and end grammar are strict" {
    const Case = struct { mode: Fixture.Mode, expected: anyerror };
    const cases = [_]Case{
        .{ .mode = .wrong_role, .expected = error.RoleMismatch },
        .{ .mode = .wrong_sequence, .expected = error.SequenceMismatch },
        .{ .mode = .wrong_operation, .expected = error.OperationOrdinal },
        .{ .mode = .skipped_operation, .expected = error.OperationOrdinal },
        .{ .mode = .wrong_point, .expected = error.PointOrdinal },
        .{ .mode = .wrapped_point, .expected = error.PointOrdinal },
        .{ .mode = .wrapped_operation, .expected = error.OperationOrdinal },
        .{ .mode = .wrong_begin, .expected = error.KindGrammar },
        .{ .mode = .early_end, .expected = error.KindGrammar },
        .{ .mode = .late_end, .expected = error.KindGrammar },
        .{ .mode = .changing_endpoint, .expected = error.OperationPointCountMismatch },
        .{ .mode = .undersized_operation, .expected = error.OperationSize },
        .{ .mode = .oversized_operation, .expected = error.OperationSize },
        .{ .mode = .self_dependency, .expected = error.SelfOrFutureDependency },
        .{ .mode = .future_own_dependency, .expected = error.SelfOrFutureDependency },
        .{ .mode = .impossible_peer, .expected = error.DependencyOutOfRange },
    };
    for (cases) |case| {
        var fixture = Fixture{ .counts = .{ 6, 0, 0 }, .mode = case.mode };
        var limits = testLimits(fixture.counts);
        if (case.mode == .changing_endpoint) limits.max_nodes_per_operation = 4;
        try std.testing.expectError(case.expected, preflight(fixture.source(), limits));
    }
}

test "overflow and insufficient explicit read budget fail before source calls" {
    var fixture = Fixture{ .counts = .{ 0, 0, 0 } };
    try std.testing.expectError(error.CountOverflow, Cursor.init(fixture.source(), .{
        .role_node_counts = .{ std.math.maxInt(u64), 0, 0 },
        .max_nodes_per_operation = 3,
        .max_source_reads = std.math.maxInt(u64),
    }));
    try std.testing.expectError(error.CountOverflow, Cursor.init(fixture.source(), .{
        .role_node_counts = .{ std.math.maxInt(u64) - 3, 1, 0 },
        .max_nodes_per_operation = 3,
        .max_source_reads = std.math.maxInt(u64),
    }));
    try std.testing.expectError(error.SourceReadBudget, Cursor.init(fixture.source(), .{
        .role_node_counts = .{ 3, 3, 3 },
        .max_nodes_per_operation = 3,
        .max_source_reads = 11,
    }));
    try std.testing.expectError(error.SourceReadBudget, Cursor.init(fixture.source(), .{
        .role_node_counts = .{ 0, 0, 0 },
        .max_nodes_per_operation = 3,
        .max_source_reads = 2,
    }));
    try std.testing.expectEqual([3]u64{ 0, 0, 0 }, fixture.calls);
}

test "post-effect grammar failure is sticky too" {
    var fixture = Fixture{ .counts = .{ 3, 0, 0 }, .mode = .early_end };
    var cursor = try Cursor.init(fixture.source(), testLimits(fixture.counts));
    try std.testing.expectError(error.KindGrammar, cursor.acceptVerified((try cursor.peek()).?));
    try std.testing.expectEqual([3]u64{ 1, 0, 0 }, cursor.verified);
    const calls = fixture.calls;
    try std.testing.expectError(error.KindGrammar, cursor.peek());
    try std.testing.expectError(error.KindGrammar, cursor.ready(.control));
    try std.testing.expectEqual(calls, fixture.calls);
}

test "two-point operation succeeds and following operation can have four points" {
    var fixture = Fixture{ .counts = .{ 6, 0, 0 }, .mode = .variable_operations };
    var limits = testLimits(fixture.counts);
    limits.max_nodes_per_operation = 4;
    var cursor = try Cursor.init(fixture.source(), limits);
    const begin = (try cursor.peek()).?;
    try std.testing.expectEqual(@as(u64, 2), begin.operation_point_count);
    try cursor.acceptVerified(begin);
    const end = (try cursor.peek()).?;
    try std.testing.expectEqual(Kind.end, end.kind);
    try std.testing.expectEqual(@as(u64, 2), end.point);
    try cursor.acceptVerified(end);
    const next_begin = (try cursor.peek()).?;
    try std.testing.expectEqual(Kind.begin, next_begin.kind);
    try std.testing.expectEqual(@as(u64, 2), next_begin.operation);
    try std.testing.expectEqual(@as(u64, 1), next_begin.point);
    try std.testing.expectEqual(@as(u64, 4), next_begin.operation_point_count);
    try finish(&cursor);
    try std.testing.expectEqual([3]u64{ 6, 0, 0 }, cursor.verified);
    try std.testing.expectEqual([3]u64{ 7, 1, 1 }, fixture.calls);
}

test "both peer dependencies are required and a ready non-first role can be accepted" {
    var fixture = Fixture{ .counts = .{ 3, 3, 3 }, .mode = .both_peers };
    var cursor = try Cursor.init(fixture.source(), testLimits(fixture.counts));
    const blocked = cursor.heads[0].?;
    try std.testing.expectEqual(Role.render, (try cursor.peek()).?.role);
    try std.testing.expectError(error.DependenciesUnverified, cursor.acceptVerified(blocked));
    try cursor.acceptVerified(cursor.heads[2].?);
    try std.testing.expectEqual([3]u64{ 0, 0, 1 }, cursor.verified);
    try std.testing.expectEqual([3]u64{ 1, 1, 2 }, fixture.calls);
    try std.testing.expect(!(try cursor.ready(.control)));
    try std.testing.expectError(error.DependenciesUnverified, cursor.acceptVerified(blocked));
    try cursor.acceptVerified(cursor.heads[1].?);
    try std.testing.expectEqual([3]u64{ 0, 1, 1 }, cursor.verified);
    try std.testing.expect(try cursor.ready(.control));
    try std.testing.expectEqualDeep(blocked, (try cursor.peek()).?);
    try cursor.acceptVerified(blocked);
    try finish(&cursor);
}

test "cycle after a verified prefix preserves all three frontiers" {
    var fixture = Fixture{ .counts = .{ 3, 3, 3 }, .mode = .prefix_cycle };
    var cursor = try Cursor.init(fixture.source(), testLimits(fixture.counts));
    for (roles) |role| {
        const node = (try cursor.peek()).?;
        try std.testing.expectEqual(role, node.role);
        try cursor.acceptVerified(node);
    }
    try std.testing.expectEqual([3]u64{ 1, 1, 1 }, cursor.verified);
    try std.testing.expectError(error.Cycle, cursor.peek());
    for (roles) |role| try std.testing.expect(!(try cursor.ready(role)));
    try std.testing.expectEqual([3]u64{ 2, 2, 2 }, fixture.calls);
}

test "EOF source error extra node and truncation are sticky after accepted end" {
    const Case = struct { mode: Fixture.Mode, actual: [3]u64, declared: [3]u64, expected: anyerror };
    const cases = [_]Case{
        .{ .mode = .fail_at_eof, .actual = .{ 3, 3, 3 }, .declared = .{ 3, 3, 3 }, .expected = error.InjectedEofSourceFailure },
        .{ .mode = .normal, .actual = .{ 6, 3, 3 }, .declared = .{ 3, 3, 3 }, .expected = error.ExtraNode },
        .{ .mode = .normal, .actual = .{ 3, 3, 3 }, .declared = .{ 6, 3, 3 }, .expected = error.Truncated },
    };
    for (cases) |case| {
        var fixture = Fixture{ .counts = case.actual, .mode = case.mode };
        var cursor = try Cursor.init(fixture.source(), testLimits(case.declared));
        try cursor.acceptVerified((try cursor.peek()).?);
        try cursor.acceptVerified((try cursor.peek()).?);
        const end = (try cursor.peek()).?;
        try std.testing.expectEqual(Kind.end, end.kind);
        try std.testing.expectError(case.expected, cursor.acceptVerified(end));
        try std.testing.expectEqual([3]u64{ 3, 0, 0 }, cursor.verified);
        try std.testing.expectEqual([3]u64{ 4, 1, 1 }, fixture.calls);
        try std.testing.expectError(case.expected, cursor.peek());
        try std.testing.expectError(case.expected, cursor.ready(.render));
        try std.testing.expectError(case.expected, cursor.acceptVerified(cursor.heads[1].?));
        try std.testing.expectEqual([3]u64{ 4, 1, 1 }, fixture.calls);
        try std.testing.expectEqual([3]u64{ 3, 0, 0 }, cursor.verified);
    }
}

test "largest valid read budget reaches source and nonempty tiny caps do not" {
    var initial_failure = Fixture{ .counts = .{ 0, 0, 0 }, .mode = .fail_initial };
    try std.testing.expectError(error.InjectedInitialSourceFailure, Cursor.init(initial_failure.source(), .{
        .role_node_counts = .{ std.math.maxInt(u64) - 3, 0, 0 },
        .max_nodes_per_operation = 3,
        .max_source_reads = std.math.maxInt(u64),
    }));
    try std.testing.expectEqual([3]u64{ 1, 0, 0 }, initial_failure.calls);
    for (0..2) |cap| {
        var fixture = Fixture{ .counts = .{ 0, 0, 0 } };
        try std.testing.expectError(error.OperationSize, Cursor.init(fixture.source(), .{
            .role_node_counts = .{ 2, 0, 0 },
            .max_nodes_per_operation = @intCast(cap),
            .max_source_reads = 5,
        }));
        try std.testing.expectEqual([3]u64{ 0, 0, 0 }, fixture.calls);
    }
}

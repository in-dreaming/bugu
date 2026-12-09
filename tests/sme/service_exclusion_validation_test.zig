//! Root integration exports Validation.ExclusionTickets using its real ledger.
const std = @import("std");
const v = @import("music").CausalRecordingV1.Validation;
const Tickets = v.ExclusionTickets;
const t = std.testing;
const Log = struct {
    entries: [64]v.Dependency = undefined,
    count: usize = 0,
    fn emit(raw: *anyopaque, edge: v.Dependency) error{DependencyCapacity}!void {
        const self: *Log = @ptrCast(@alignCast(raw));
        if (self.count == self.entries.len) return error.DependencyCapacity;
        self.entries[self.count] = edge;
        self.count += 1;
    }
    fn sink(self: *Log) v.DependencySink {
        return .{ .context = self, .emit = emit };
    }
};
fn worker(operation: u64, job: u64) Tickets.Scope {
    return .{
        .key = .{ .role = .worker, .ordinal = operation },
        .owner = .{ .worker = .{ .job = job } },
        .claim = .{ .role = .worker, .operation = operation, .site = .worker_claim, .occurrence = 1, .edge = .before },
        .release = .{ .role = .worker, .operation = operation, .site = .worker_idle, .generation = job, .occurrence = 1, .edge = .after },
    };
}
fn close(operation: u64, parent: u64, index: u16, generation: u64, occurrence: u32) Tickets.Scope {
    return .{
        .key = .{ .role = .control, .ordinal = operation },
        .owner = .{ .stream_close = .{ .handle = .{ .index = index, .generation = generation }, .parent_attempt = parent } },
        .claim = .{ .role = .control, .operation = operation, .site = .stream_close_claim, .index = index, .generation = generation, .occurrence = occurrence, .edge = .before },
        .release = .{ .role = .control, .operation = operation, .site = .stream_close_idle, .index = index, .generation = generation, .occurrence = occurrence, .edge = .after },
    };
}
fn observe(proof: *Tickets, deps: *v.Dependencies, scope: Tickets.Scope, ticket: u64) !void {
    try proof.observeFact(deps, scope.key, .{ .ticket = ticket, .owner = scope.owner });
}

test "exclusion ticket proof gives exact adjacent edges in both cross-role lane orders" {
    const scopes = [_]Tickets.Scope{ worker(1, 0), close(7, 41, 1, 3, 1), worker(2, 0) };
    for (0..4) |arrival| {
        var log: Log = .{};
        var deps = try v.Dependencies.init(8, 8192, log.sink());
        var proof: Tickets = undefined;
        try proof.initInto(8);
        const order = if (arrival & 1 == 0) [_]usize{ 0, 1, 2 } else [_]usize{ 1, 0, 2 };
        if (arrival & 2 == 0) {
            for (order) |i| try observe(&proof, &deps, scopes[i], i + 1);
            for (scopes) |scope| try proof.expectScope(&deps, scope);
        } else {
            for (order) |i| try proof.expectScope(&deps, scopes[i]);
            for (scopes, 1..) |scope, ticket| try observe(&proof, &deps, scope, ticket);
        }
        try t.expectEqual(@as(usize, 2), log.count);
        try t.expectEqualDeep(v.Dependency{ .before = scopes[0].release, .after = scopes[1].claim }, log.entries[0]);
        try t.expectEqualDeep(v.Dependency{ .before = scopes[1].release, .after = scopes[2].claim }, log.entries[1]);
        try proof.closeOperation(&deps, scopes[0].key);
        try proof.closeOperation(&deps, scopes[2].key);
        try proof.closeOperation(&deps, scopes[1].key);
        try t.expectEqual(@as(usize, 1), deps.pending_total);
        try proof.finish(&deps);
        try t.expectEqual(@as(usize, 0), deps.pending_total);
    }
}

test "exclusion same Control operation and parent permits two unsorted stream identities" {
    const scopes = [_]Tickets.Scope{ close(7, 41, 9, 3, 1), close(7, 41, 2, 8, 1) };
    var log: Log = .{};
    var deps = try v.Dependencies.init(4, 8192, log.sink());
    var proof: Tickets = undefined;
    try proof.initInto(4);
    for (scopes, 1..) |scope, ticket| {
        try observe(&proof, &deps, scope, ticket);
        try proof.expectScope(&deps, scope);
    }
    try t.expectEqual(@as(usize, 2), deps.pending_total); // duplicate tombstone is still live
    try t.expectEqual(@as(usize, 1), log.count);
    try t.expectEqualDeep(v.Dependency{ .before = scopes[0].release, .after = scopes[1].claim }, log.entries[0]);
    try proof.closeOperation(&deps, scopes[0].key);
    try t.expectEqual(@as(usize, 1), deps.pending_total);
    try proof.finish(&deps);
    try t.expectEqual(@as(usize, 0), deps.pending_total);
}

test "exclusion duplicate expectations fail both before and after their row can retire" {
    const first = close(7, 41, 9, 3, 1);
    const second = close(7, 41, 2, 8, 1);
    for ([_]bool{ false, true }) |closed| {
        var deps = try v.Dependencies.init(4, 8192, null);
        var proof: Tickets = undefined;
        try proof.initInto(4);
        try observe(&proof, &deps, first, 1);
        try proof.expectScope(&deps, first);
        try observe(&proof, &deps, second, 2);
        try proof.expectScope(&deps, second);
        if (closed) try proof.closeOperation(&deps, first.key);
        try t.expectError(error.DuplicateAcquisition, proof.expectScope(&deps, first));
        try t.expectError(error.Incomplete, proof.finish(&deps));
    }
}

test "exclusion same-role ticket or obligation reversal cannot impersonate cross-role lane reversal" {
    const first = close(7, 41, 9, 3, 1);
    const second = close(7, 41, 2, 8, 1);
    var deps = try v.Dependencies.init(4, 8192, null);
    var proof: Tickets = undefined;
    try proof.initInto(4);
    try observe(&proof, &deps, first, 2);
    try t.expectError(error.FutureReference, observe(&proof, &deps, second, 1));
    deps = try v.Dependencies.init(4, 8192, null);
    try proof.initInto(4);
    try observe(&proof, &deps, first, 1);
    try observe(&proof, &deps, second, 2);
    try proof.expectScope(&deps, second);
    try t.expectError(error.FutureReference, proof.expectScope(&deps, first));
}

test "exclusion rejects missing first middle and final scopes despite contiguous observed prefix" {
    const one = worker(1, 0);
    const two = worker(2, 0);
    var deps = try v.Dependencies.init(8, 8192, null);
    var proof: Tickets = undefined;
    try proof.initInto(8);
    try observe(&proof, &deps, one, 1);
    try t.expectError(error.MissingAcquisition, proof.finish(&deps));
    deps = try v.Dependencies.init(8, 8192, null);
    try proof.initInto(8);
    try proof.expectScope(&deps, one);
    try t.expectError(error.MissingPublication, proof.finish(&deps));
    deps = try v.Dependencies.init(8, 8192, null);
    try proof.initInto(8);
    try observe(&proof, &deps, one, 2);
    try proof.expectScope(&deps, one);
    try proof.closeOperation(&deps, one.key);
    try t.expectError(error.MissingPublication, proof.finish(&deps));
    deps = try v.Dependencies.init(8, 8192, null);
    try proof.initInto(8);
    try observe(&proof, &deps, one, 1);
    try proof.expectScope(&deps, one);
    try proof.closeOperation(&deps, one.key);
    try observe(&proof, &deps, two, 3);
    try proof.expectScope(&deps, two);
    try proof.closeOperation(&deps, two.key);
    try t.expectError(error.MissingPublication, proof.finish(&deps));
    deps = try v.Dependencies.init(8, 8192, null);
    try proof.initInto(8);
    try observe(&proof, &deps, one, 1);
    try proof.expectScope(&deps, one);
    try proof.closeOperation(&deps, one.key);
    try proof.expectScope(&deps, two);
    try t.expectError(error.MissingPublication, proof.closeOperation(&deps, two.key));
    deps = try v.Dependencies.init(8, 8192, null);
    try proof.initInto(8);
    try t.expectError(error.MissingAcquisition, proof.closeOperation(&deps, one.key));
}

test "exclusion duplicate tickets and full-owner mismatches never match an unrelated scope" {
    const one = worker(1, 0);
    var deps = try v.Dependencies.init(8, 8192, null);
    var proof: Tickets = undefined;
    try proof.initInto(8);
    try observe(&proof, &deps, one, 1);
    try t.expectError(error.DuplicatePublication, observe(&proof, &deps, close(7, 41, 1, 3, 1), 1));
    for (0..3) |field| {
        deps = try v.Dependencies.init(8, 8192, null);
        try proof.initInto(8);
        const expected = close(7, 41, 1, 3, 1);
        var actual = expected;
        switch (field) {
            0 => actual.owner.stream_close.parent_attempt += 1,
            1 => actual.owner.stream_close.handle.index += 1,
            2 => actual.owner.stream_close.handle.generation += 1,
            else => unreachable,
        }
        try observe(&proof, &deps, actual, 1);
        try proof.expectScope(&deps, expected);
        try t.expectError(error.MissingAcquisition, proof.closeOperation(&deps, expected.key));
    }
}

test "exclusion endpoint roles sites identities and occurrences are exact" {
    for (0..7) |field| {
        var deps = try v.Dependencies.init(8, 8192, null);
        var proof: Tickets = undefined;
        try proof.initInto(8);
        var scope = close(7, 41, 1, 3, 1);
        switch (field) {
            0 => scope.claim.role = .worker,
            1 => scope.release.operation += 1,
            2 => scope.claim.site = .worker_claim,
            3 => scope.release.index += 1,
            4 => scope.claim.generation += 1,
            5 => scope.claim.occurrence = 0,
            6 => scope.release.occurrence += 1,
            else => unreachable,
        }
        try t.expectError(error.InvalidEvidence, proof.expectScope(&deps, scope));
    }
    var deps = try v.Dependencies.init(8, 8192, null);
    var proof: Tickets = undefined;
    try proof.initInto(8);
    try t.expectError(error.UnrepresentedCut, proof.observeFact(&deps, .{ .role = .worker, .ordinal = 1 }, .{ .ticket = 1, .owner = .{ .prepare_asset = .{ .sound_index = 0, .asset = 11, .encoded_hash = @splat(7) } } }));
    try t.expectError(error.Incomplete, proof.finish(&deps));
}

test "exclusion held rows share the real 256 aggregate budget and charged work limit" {
    var deps = try v.Dependencies.init(256, 1_048_576, null);
    try deps.publish(.{ .domain = .job_selected, .index = 0, .generation = 99 }, .{ .role = .control, .operation = 1, .site = .job_queued, .occurrence = 1, .edge = .after });
    var proof: Tickets = undefined;
    try proof.initInto(256);
    for (0..255) |index| try proof.expectScope(&deps, close(7, 41, @intCast(index), 3, 1));
    try t.expectEqual(@as(usize, 256), deps.pending_total);
    try t.expectError(error.DependencyCapacity, proof.expectScope(&deps, close(7, 41, 255, 3, 1)));
    try t.expectEqual(@as(usize, 255), proof.count);
    deps = try v.Dependencies.init(8, 1, null);
    try proof.initInto(8);
    try t.expectError(error.WorkBudget, proof.expectScope(&deps, worker(1, 0)));
    try t.expectEqual(@as(u64, 1), deps.work);
    try t.expectError(error.Incomplete, proof.finish(&deps));
}

test "exclusion repeated empty Worker jobs retain unique operations with bounded retirement" {
    var log: Log = .{};
    var deps = try v.Dependencies.init(2, 8192, log.sink());
    var proof: Tickets = undefined;
    try proof.initInto(2);
    for (1..33) |operation| {
        const scope = worker(operation, 0);
        try proof.expectScope(&deps, scope);
        try observe(&proof, &deps, scope, operation);
        try proof.closeOperation(&deps, scope.key);
        try t.expectEqual(@as(usize, 1), deps.pending_total);
    }
    try t.expectEqual(@as(usize, 2), deps.high_water);
    try t.expectEqual(@as(usize, 31), log.count);
    try proof.finish(&deps);
    try t.expectEqual(@as(usize, 0), deps.pending_total);
}

// Service.close is the legitimate no-parent wrapper around closeObserved.
// Its exact zero identity must not be changed into an invented parent read.
test "exclusion no-parent close retains exact zero parent identity" {
    var log: Log = .{};
    var deps = try v.Dependencies.init(4, 8192, log.sink());
    var proof: Tickets = undefined;
    try proof.initInto(4);
    const scope = close(1, 0, 2, 3, 1);
    try observe(&proof, &deps, scope, 1);
    try proof.expectScope(&deps, scope);
    try proof.closeOperation(&deps, scope.key);
    try proof.finish(&deps);
    try t.expectEqual(@as(usize, 0), deps.pending_total);
    try t.expectEqual(@as(usize, 0), log.count);
}

test "exclusion close endpoints retain independent real site occurrences" {
    var log: Log = .{};
    var deps = try v.Dependencies.init(4, 8192, log.sink());
    var proof: Tickets = undefined;
    try proof.initInto(4);
    const first = close(1, 10, 2, 3, 1);
    var later = close(1, 12, 2, 3, 3);
    // An intervening failed busy claim has no matching release. The root
    // still rejects that unsupported prefix; this helper must not fabricate
    // an idle occurrence merely to make the successful endpoints equal.
    later.release.occurrence = 2;
    try observe(&proof, &deps, first, 1);
    try proof.expectScope(&deps, first);
    try observe(&proof, &deps, later, 2);
    try proof.expectScope(&deps, later);
    try t.expectEqual(@as(usize, 1), log.count);
    try t.expectEqualDeep(v.Dependency{ .before = first.release, .after = later.claim }, log.entries[0]);
    try t.expectEqualDeep(later.release, proof.last_release.?);
    try proof.closeOperation(&deps, first.key);
    try proof.finish(&deps);
}

fn claimKind(scope: Tickets.Scope) v.format.ServiceClaimKind {
    return switch (scope.owner) {
        .worker => .worker,
        .stream_close => |value| .{ .stream_close = .{ .handle = value.handle, .parent_attempt = value.parent_attempt } },
        .prepare_asset => unreachable,
    };
}
fn claimed(proof: *Tickets, deps: *v.Dependencies, scope: Tickets.Scope, ordinal: u64, observed: u64) !void {
    const tag: u64 = if (scope.key.role == .worker) 2 else 1;
    try proof.observeClaim(deps, scope.key, .{ .kind = claimKind(scope), .token = ordinal * 4 + tag, .observed = observed });
}
fn rulesTwoWorker(proof: *Tickets, deps: *v.Dependencies, operation: u64, ticket: u64) !Tickets.Scope {
    const scope = worker(operation, 0);
    try claimed(proof, deps, scope, operation, 0);
    try observe(proof, deps, scope, ticket);
    try proof.expectScope(deps, scope);
    try released(proof, deps, scope, operation * 4 + 2, ticket);
    try proof.closeOperation(deps, scope.key);
    return scope;
}
fn released(proof: *Tickets, deps: *v.Dependencies, scope: Tickets.Scope, token: u64, ticket: u64) !void {
    try proof.observeWorkerRelease(deps, scope.key, .{ .token = token, .ticket = ticket }, .{ .role = .worker, .operation = scope.key.ordinal, .site = .worker_release_progress, .index = token, .generation = ticket, .occurrence = 1, .edge = .after });
}
fn releaseRead(proof: *Tickets, deps: *v.Dependencies, operation: u64, token: u64, after_claims: u64) !void {
    const key: v.format.OperationKey = .{ .role = .control, .ordinal = operation };
    try proof.observeReleaseRead(deps, key, token, after_claims, .{ .role = .control, .operation = operation, .site = .control_release_progress, .occurrence = 1, .edge = .before });
}

test "rules two busy close proves both inner edges in either producer arrival order" {
    for (0..4) |order| {
        var log: Log = .{};
        var deps = try v.Dependencies.init(16, 65536, log.sink());
        var proof: Tickets = undefined;
        try proof.initIntoRules(16, 2);
        const holder = worker(1, 0);
        const failed = close(1, 41, 2, 3, 1);
        if (order & 1 == 0) _ = try rulesTwoWorker(&proof, &deps, 1, 1);
        if (order & 2 == 0) {
            try claimed(&proof, &deps, failed, 1, 6);
            try proof.expectBusyClose(&deps, failed.key, claimKind(failed), failed.claim);
        } else {
            try proof.expectBusyClose(&deps, failed.key, claimKind(failed), failed.claim);
            try claimed(&proof, &deps, failed, 1, 6);
        }
        try proof.closeOperation(&deps, failed.key);
        if (order & 1 != 0) _ = try rulesTwoWorker(&proof, &deps, 1, 1);
        try t.expectEqual(@as(usize, 2), log.count);
        var acquired = holder.claim;
        acquired.edge = .after;
        var read = failed.claim;
        read.edge = .after;
        var release = holder.release;
        release.edge = .before;
        try t.expectEqualDeep(v.Dependency{ .before = acquired, .after = failed.claim }, log.entries[0]);
        try t.expectEqualDeep(v.Dependency{ .before = read, .after = release }, log.entries[1]);
        try proof.finish(&deps);
        try t.expectEqual(@as(usize, 0), deps.pending_total);
    }
}

test "rules two completed older holder survives Worker lead until paired Control FIFO watermark" {
    var log: Log = .{};
    var deps = try v.Dependencies.init(16, 65536, log.sink());
    var proof: Tickets = undefined;
    try proof.initIntoRules(16, 2);
    const first = try rulesTwoWorker(&proof, &deps, 1, 1);
    const second = try rulesTwoWorker(&proof, &deps, 2, 2);
    try t.expectEqual(@as(usize, 2), proof.count);
    const one = close(1, 41, 2, 3, 1);
    const two = close(2, 42, 2, 3, 1);
    try claimed(&proof, &deps, one, 1, 6);
    try claimed(&proof, &deps, two, 2, 10);
    // Host claim2 alone cannot discard holder1 before readiness claim1 arrives.
    try t.expectEqual(@as(u64, 0), proof.control_watermark);
    try proof.expectBusyClose(&deps, one.key, claimKind(one), one.claim);
    try proof.closeOperation(&deps, one.key);
    try t.expectEqual(@as(u64, 1), proof.control_watermark);
    try t.expectEqual(@as(usize, 2), proof.count);
    try proof.expectBusyClose(&deps, two.key, claimKind(two), two.claim);
    try proof.closeOperation(&deps, two.key);
    try t.expectEqual(@as(u64, 2), proof.control_watermark);
    // The old publication point remains until an actual release-progress read.
    try t.expectEqual(@as(usize, 2), proof.count);
    try t.expectEqual(@as(usize, 5), log.count);
    try t.expectEqualDeep(v.Dependency{ .before = first.release, .after = second.claim }, log.entries[0]);
    try proof.finish(&deps);
    try t.expectEqual(@as(usize, 0), deps.pending_total);
}

test "rules two missing wrong holder or close identity cannot satisfy real busy read" {
    for (0..5) |mutation| {
        var deps = try v.Dependencies.init(16, 65536, null);
        var proof: Tickets = undefined;
        try proof.initIntoRules(16, 2);
        if (mutation != 0) _ = try rulesTwoWorker(&proof, &deps, 1, 1);
        const failed = close(1, 41, 2, 3, 1);
        var actual = failed;
        switch (mutation) {
            2 => actual.owner.stream_close.handle.index += 1,
            3 => actual.owner.stream_close.handle.generation += 1,
            4 => actual.owner.stream_close.parent_attempt += 1,
            else => {},
        }
        try claimed(&proof, &deps, actual, 1, if (mutation == 1) 10 else 6);
        try proof.expectBusyClose(&deps, failed.key, claimKind(failed), failed.claim);
        if (mutation >= 2) {
            try t.expectError(error.MissingAcquisition, proof.closeOperation(&deps, failed.key));
        } else {
            try proof.closeOperation(&deps, failed.key);
            try t.expectError(error.MissingPublication, proof.finish(&deps));
        }
    }
}

test "rules two claims share aggregate budget and cannot silently retire no-close Worker lead" {
    var deps = try v.Dependencies.init(4, 65536, null);
    var proof: Tickets = undefined;
    try proof.initIntoRules(4, 2);
    for (1..4) |operation| _ = try rulesTwoWorker(&proof, &deps, operation, operation);
    try t.expectEqual(@as(usize, 3), deps.pending_total);
    try t.expectEqual(@as(u64, 0), proof.control_watermark);
    const next = worker(4, 0);
    try claimed(&proof, &deps, next, 4, 0);
    try t.expectEqual(@as(usize, 4), deps.pending_total);
    try t.expectError(error.DependencyCapacity, observe(&proof, &deps, next, 4));
    try t.expectEqual(@as(usize, 4), deps.high_water);
}

test "rules two missing successful claim and unsupported WorkerBusy remain rejected" {
    var deps = try v.Dependencies.init(8, 8192, null);
    var proof: Tickets = undefined;
    try proof.initIntoRules(8, 2);
    const holder = worker(1, 0);
    try observe(&proof, &deps, holder, 1);
    try proof.expectScope(&deps, holder);
    try t.expectError(error.MissingPublication, proof.closeOperation(&deps, holder.key));
    deps = try v.Dependencies.init(8, 8192, null);
    try proof.initIntoRules(8, 2);
    try t.expectError(error.UnrepresentedCut, claimed(&proof, &deps, holder, 1, 5));
}

test "rules two malformed namespace continuity duplicate and false busy claims reject" {
    const failed = close(1, 41, 2, 3, 1);
    for ([_]u64{ 0, 1, 2, 4, 6, 7, 9 }) |token| {
        var deps = try v.Dependencies.init(8, 8192, null);
        var proof: Tickets = undefined;
        try proof.initIntoRules(8, 2);
        try t.expectError(error.InvalidEvidence, proof.observeClaim(&deps, failed.key, .{ .kind = claimKind(failed), .token = token, .observed = 6 }));
    }
    for ([_]u64{ 1, 2, 3, 4, 5, 7, 9 }) |observed| {
        var deps = try v.Dependencies.init(8, 8192, null);
        var proof: Tickets = undefined;
        try proof.initIntoRules(8, 2);
        try t.expectError(error.InvalidEvidence, claimed(&proof, &deps, failed, 1, observed));
    }
    {
        var deps = try v.Dependencies.init(8, 8192, null);
        var proof: Tickets = undefined;
        try proof.initIntoRules(8, 2);
        try claimed(&proof, &deps, failed, 1, 6);
        try t.expectError(error.InvalidEvidence, claimed(&proof, &deps, failed, 1, 6));
    }
    {
        var deps = try v.Dependencies.init(8, 8192, null);
        var proof: Tickets = undefined;
        try proof.initIntoRules(8, 2);
        try claimed(&proof, &deps, failed, 1, 0);
        try t.expectError(error.InvalidEvidence, proof.expectBusyClose(&deps, failed.key, claimKind(failed), failed.claim));
    }
    {
        var deps = try v.Dependencies.init(8, 8192, null);
        var proof: Tickets = undefined;
        try proof.initIntoRules(8, 2);
        try claimed(&proof, &deps, failed, 1, 6);
        try t.expectError(error.InvalidEvidence, proof.expectScope(&deps, failed));
    }
    {
        var deps = try v.Dependencies.init(8, 8192, null);
        var proof: Tickets = undefined;
        try proof.initInto(8);
        try t.expectError(error.UnsupportedOperation, claimed(&proof, &deps, failed, 1, 6));
    }
}

test "rules two Control watermark never moves backwards for later real busy observations" {
    var deps = try v.Dependencies.init(16, 65536, null);
    var proof: Tickets = undefined;
    try proof.initIntoRules(16, 2);
    // Leave both holders unclosed so retirement cannot itself hide the stale row.
    for (1..3) |operation| {
        const scope = worker(operation, 0);
        try claimed(&proof, &deps, scope, operation, 0);
        try observe(&proof, &deps, scope, operation);
        try proof.expectScope(&deps, scope);
    }
    const later = close(1, 41, 2, 3, 1);
    try claimed(&proof, &deps, later, 1, 10);
    try proof.expectBusyClose(&deps, later.key, claimKind(later), later.claim);
    try proof.closeOperation(&deps, later.key);
    try t.expectEqual(@as(u64, 2), proof.control_watermark);
    const stale = close(2, 42, 2, 3, 1);
    try claimed(&proof, &deps, stale, 2, 6);
    try t.expectError(error.FutureReference, proof.expectBusyClose(&deps, stale.key, claimKind(stale), stale.claim));
}

test "rules two retired holder cannot be revived by a later failed claim token" {
    var deps = try v.Dependencies.init(16, 65536, null);
    var proof: Tickets = undefined;
    try proof.initIntoRules(16, 2);
    _ = try rulesTwoWorker(&proof, &deps, 1, 1);
    _ = try rulesTwoWorker(&proof, &deps, 2, 2);
    const later = close(1, 41, 2, 3, 1);
    try claimed(&proof, &deps, later, 1, 10);
    try proof.expectBusyClose(&deps, later.key, claimKind(later), later.claim);
    try proof.closeOperation(&deps, later.key);
    try releaseRead(&proof, &deps, 2, 10, 1);
    try t.expectEqual(@as(usize, 1), proof.count);
    const stale = close(3, 42, 2, 3, 1);
    try claimed(&proof, &deps, stale, 2, 6);
    try proof.expectBusyClose(&deps, stale.key, claimKind(stale), stale.claim);
    try proof.closeOperation(&deps, stale.key);
    try t.expectError(error.MissingPublication, proof.finish(&deps));
}

test "rules two paired Control order rejects a reordered readiness close identity" {
    var deps = try v.Dependencies.init(16, 65536, null);
    var proof: Tickets = undefined;
    try proof.initIntoRules(16, 2);
    _ = try rulesTwoWorker(&proof, &deps, 1, 1);
    const first = close(1, 41, 2, 3, 1);
    const second = close(1, 42, 2, 3, 2);
    try claimed(&proof, &deps, first, 1, 6);
    try claimed(&proof, &deps, second, 2, 6);
    try t.expectError(error.InvalidEvidence, proof.expectBusyClose(&deps, second.key, claimKind(second), second.claim));
}

test "rules two successful Control claim advances watermark only after exact scope pairing" {
    var log: Log = .{};
    var deps = try v.Dependencies.init(16, 65536, log.sink());
    var proof: Tickets = undefined;
    try proof.initIntoRules(16, 2);
    const holder = try rulesTwoWorker(&proof, &deps, 1, 1);
    const success = close(1, 0, 2, 3, 1);
    try claimed(&proof, &deps, success, 1, 0);
    try observe(&proof, &deps, success, 2);
    try t.expectEqual(@as(u64, 0), proof.control_watermark);
    try t.expectEqual(@as(usize, 3), deps.pending_total);
    try proof.expectScope(&deps, success);
    try t.expectEqual(@as(u64, 2), proof.control_watermark);
    try t.expectEqual(@as(usize, 2), deps.pending_total);
    try t.expectEqual(@as(usize, 1), log.count);
    try t.expectEqualDeep(v.Dependency{ .before = holder.release, .after = success.claim }, log.entries[0]);
    try proof.closeOperation(&deps, success.key);
    try proof.finish(&deps);
    try t.expectEqual(@as(usize, 0), deps.pending_total);
}

test "release progress acquire uses the independent delayed post-unlock publication" {
    var log: Log = .{};
    var deps = try v.Dependencies.init(16, 65536, log.sink());
    var proof: Tickets = undefined;
    try proof.initIntoRules(16, 2);
    const one = worker(1, 0);
    try claimed(&proof, &deps, one, 1, 0);
    try observe(&proof, &deps, one, 1);
    try proof.expectScope(&deps, one);
    try releaseRead(&proof, &deps, 1, 6, 0);
    try t.expectEqual(@as(usize, 0), log.count);
    try t.expectEqual(@as(u64, 0), proof.released_through_ticket);
    try released(&proof, &deps, one, 6, 1);
    try proof.closeOperation(&deps, one.key);
    try t.expectEqual(@as(usize, 1), log.count);
    const publication: v.Point = .{ .role = .worker, .operation = 1, .site = .worker_release_progress, .index = 6, .generation = 1, .occurrence = 1, .edge = .after };
    const read: v.Point = .{ .role = .control, .operation = 1, .site = .control_release_progress, .occurrence = 1, .edge = .before };
    try t.expectEqualDeep(v.Dependency{ .before = publication, .after = read }, log.entries[0]);
    _ = try rulesTwoWorker(&proof, &deps, 2, 2);
    var after_read = read;
    after_read.edge = .after;
    const next_before: v.Point = .{ .role = .worker, .operation = 2, .site = .worker_release_progress, .index = 10, .generation = 2, .occurrence = 1, .edge = .before };
    try t.expectEqualDeep(v.Dependency{ .before = after_read, .after = next_before }, log.entries[2]);
    try proof.finish(&deps);
    try t.expectEqual(@as(usize, 0), deps.pending_total);
}

test "release progress initial zero has only the exact first-publication upper edge" {
    for ([_]bool{ false, true }) |worker_first| {
        var log: Log = .{};
        var deps = try v.Dependencies.init(8, 65536, log.sink());
        var proof: Tickets = undefined;
        try proof.initIntoRules(8, 2);
        if (worker_first) _ = try rulesTwoWorker(&proof, &deps, 1, 1);
        try releaseRead(&proof, &deps, 1, 0, 0);
        if (!worker_first) _ = try rulesTwoWorker(&proof, &deps, 1, 1);
        try t.expectEqual(@as(usize, 1), log.count);
        try t.expectEqualDeep(v.Dependency{
            .before = .{ .role = .control, .operation = 1, .site = .control_release_progress, .occurrence = 1, .edge = .after },
            .after = .{ .role = .worker, .operation = 1, .site = .worker_release_progress, .index = 6, .generation = 1, .occurrence = 1, .edge = .before },
        }, log.entries[0]);
        try proof.finish(&deps);
        try t.expectEqual(@as(usize, 0), deps.pending_total);
    }
}

test "release progress retires steady Worker holders with the original small aggregate cap" {
    var deps = try v.Dependencies.init(6, 1_048_576, null);
    var proof: Tickets = undefined;
    try proof.initIntoRules(6, 2);
    for (1..81) |operation| {
        _ = try rulesTwoWorker(&proof, &deps, operation, operation);
        try releaseRead(&proof, &deps, operation, operation * 4 + 2, 0);
        try t.expectEqual(@as(usize, 1), proof.count);
        try t.expectEqual(@as(usize, 2), deps.pending_total);
    }
    try t.expect(deps.high_water <= 6);
    try proof.finish(&deps);
    try t.expectEqual(@as(usize, 0), deps.pending_total);
}

test "release progress waits for earlier real busy readiness before retiring its older holder" {
    var deps = try v.Dependencies.init(16, 65536, null);
    var proof: Tickets = undefined;
    try proof.initIntoRules(16, 2);
    _ = try rulesTwoWorker(&proof, &deps, 1, 1);
    _ = try rulesTwoWorker(&proof, &deps, 2, 2);
    const busy = close(1, 41, 2, 3, 1);
    try claimed(&proof, &deps, busy, 1, 6);
    try releaseRead(&proof, &deps, 2, 10, 1);
    try t.expectEqual(@as(usize, 2), proof.count);
    try t.expectEqual(@as(u64, 0), proof.release_read_floor);
    try t.expectEqual(@as(u64, 0), proof.paired_control);
    try proof.expectBusyClose(&deps, busy.key, claimKind(busy), busy.claim);
    try proof.closeOperation(&deps, busy.key);
    try t.expectEqual(@as(u64, 2), proof.release_read_floor);
    try t.expectEqual(@as(usize, 1), proof.count);
    try proof.finish(&deps);
}

test "release progress delayed publication still rejects later busy read of already released holder" {
    var deps = try v.Dependencies.init(16, 65536, null);
    var proof: Tickets = undefined;
    try proof.initIntoRules(16, 2);
    try releaseRead(&proof, &deps, 1, 6, 0);
    const busy = close(1, 41, 2, 3, 1);
    try claimed(&proof, &deps, busy, 1, 6);
    try proof.expectBusyClose(&deps, busy.key, claimKind(busy), busy.claim);
    const holder = worker(1, 0);
    try claimed(&proof, &deps, holder, 1, 0);
    try observe(&proof, &deps, holder, 1);
    try proof.expectScope(&deps, holder);
    try t.expectEqual(@as(u64, 0), proof.paired_control);
    try t.expectError(error.FutureReference, released(&proof, &deps, holder, 6, 1));
}

test "release progress rejects missing publication token ticket order wrap and fabricated claim prefix" {
    for (0..6) |mutation| {
        var deps = try v.Dependencies.init(8, 65536, null);
        var proof: Tickets = undefined;
        try proof.initIntoRules(8, 2);
        const holder = worker(1, 0);
        try claimed(&proof, &deps, holder, 1, 0);
        try observe(&proof, &deps, holder, 1);
        try proof.expectScope(&deps, holder);
        if (mutation == 0) {
            try t.expectError(error.MissingPublication, proof.closeOperation(&deps, holder.key));
            continue;
        }
        const token: u64 = switch (mutation) {
            1 => 1,
            2 => 5,
            3 => 10,
            4 => std.math.maxInt(u64) - 1,
            else => 6,
        };
        try t.expectError(error.InvalidEvidence, released(&proof, &deps, holder, token, if (mutation == 5) 2 else 1));
    }
    {
        var deps = try v.Dependencies.init(8, 65536, null);
        var proof: Tickets = undefined;
        try proof.initIntoRules(8, 2);
        try t.expectError(error.FutureReference, releaseRead(&proof, &deps, 1, 0, 1));
    }
    {
        var deps = try v.Dependencies.init(8, 65536, null);
        var proof: Tickets = undefined;
        try proof.initIntoRules(8, 2);
        _ = try rulesTwoWorker(&proof, &deps, 1, 1);
        try releaseRead(&proof, &deps, 1, 6, 0);
        try t.expectError(error.FutureReference, releaseRead(&proof, &deps, 2, 0, 0));
    }
    {
        var deps = try v.Dependencies.init(8, 65536, null);
        var proof: Tickets = undefined;
        try proof.initIntoRules(8, 2);
        try releaseRead(&proof, &deps, 1, 6, 0);
        try t.expectError(error.MissingPublication, proof.finish(&deps));
    }
}

test "release progress equal-value transfer cannot erase an earlier unpaired Control barrier" {
    var deps = try v.Dependencies.init(16, 65536, null);
    var proof: Tickets = undefined;
    try proof.initIntoRules(16, 2);
    _ = try rulesTwoWorker(&proof, &deps, 1, 1);
    const first = close(1, 41, 2, 3, 1);
    const second = close(2, 42, 2, 3, 1);
    try claimed(&proof, &deps, first, 1, 6);
    try releaseRead(&proof, &deps, 2, 6, 1);
    try claimed(&proof, &deps, second, 2, 6);
    try releaseRead(&proof, &deps, 3, 6, 2);
    try t.expectEqual(@as(usize, 2), proof.release_read_count);
    try proof.expectBusyClose(&deps, first.key, claimKind(first), first.claim);
    try t.expectEqual(@as(u64, 1), proof.released_through_ticket);
    try t.expectError(error.FutureReference, proof.expectBusyClose(&deps, second.key, claimKind(second), second.claim));
}

test "release progress repeated proved equal reads keep one charged upper wait" {
    var deps = try v.Dependencies.init(4, 65536, null);
    var proof: Tickets = undefined;
    try proof.initIntoRules(4, 2);
    _ = try rulesTwoWorker(&proof, &deps, 1, 1);
    for (1..301) |operation| {
        try releaseRead(&proof, &deps, operation, 6, 0);
        try t.expectEqual(@as(usize, 1), proof.release_read_count);
        try t.expectEqual(@as(usize, 2), deps.pending_total);
    }
    try proof.finish(&deps);
    try t.expectEqual(@as(usize, 0), deps.pending_total);
}

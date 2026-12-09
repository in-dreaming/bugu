//! Isolated ownership-helper tests. The integrating test root exposes
//! Validation.Lifetimes; no build graph or production facade is changed here.
//! A test action sink is NOT a replacement for the public causal-cut validator.
const std = @import("std");
const l = @import("music").CausalRecordingV1.Validation.Lifetimes;
const t = std.testing;
const group: l.Handle = .{ .index = 2, .generation = 11 };
const block: l.Handle = .{ .index = 0, .generation = 13 };
const plan: l.Handle = .{ .index = 0, .generation = 17 };

const Log = struct {
    held: [256]?l.Pending = @splat(null),
    pending: usize = 0,
    peak: usize = 0,
    limit: usize = 256,
    work: u64 = 0,
    bound: usize = 0,
    retired_blocks: usize = 0,
    retired_plans: usize = 0,
    retired_groups: usize = 0,
    empty_source_polls: usize = 0,
    terminal_reads: usize = 0,
    terminal_generation: u64 = 0,
    refuse_retirement: bool = false,
    reject_unrepresented_scan: bool = false,
    fn emit(raw: *anyopaque, action: l.Action) anyerror!void {
        const self: *Log = @ptrCast(@alignCast(raw));
        switch (action) {
            .reserve => |token| {
                if (self.pending == self.limit) return error.DependencyCapacity;
                for (self.held) |entry| if (entry) |v| if (std.meta.eql(v, token)) return error.DuplicateReservation;
                for (&self.held) |*entry| if (entry.* == null) {
                    entry.* = token;
                    self.pending += 1;
                    self.peak = @max(self.peak, self.pending);
                    return;
                };
                return error.DependencyCapacity;
            },
            .release => |token| {
                for (&self.held) |*entry| if (entry.*) |v| if (std.meta.eql(v, token)) {
                    entry.* = null;
                    if (self.pending == 0) return error.InvalidEvidence;
                    self.pending -= 1;
                    return;
                };
                return error.MissingReservation;
            },
            .charge => |count| self.work += count,
            .bind_publication => self.bound += 1,
            .retire_block => {
                if (self.refuse_retirement) return error.UnrepresentedCut;
                self.retired_blocks += 1;
            },
            .retire_plan => self.retired_plans += 1,
            .retire_group_references => self.retired_groups += 1,
            .terminal_scan_cut => |cut| {
                self.terminal_reads += 1;
                self.terminal_generation = cut.generation;
            },
            .source_switch_empty_cut => self.empty_source_polls += 1,
            .source_final_cut => |cut| {
                if (cut.fact.key.ordinal != cut.key.tick_serial) return error.StaleReference;
            },
            .control_cut => |cut| if (self.reject_unrepresented_scan and cut.value == .slot_scan) {
                const scan = cut.value.slot_scan;
                for (0..scan.count) |i| if (scan.state(i) == .prepared or scan.state(i) == .queued or scan.state(i) == .partially_executed) return error.UnrepresentedCut;
            },
            else => {},
        }
    }
    fn sink(self: *Log) l.Sink {
        return .{ .context = self, .emit = emit };
    }
};
fn key(attempt: u64) l.QueryKey {
    return .{ .interval_id = 1, .tick_serial = 1, .attempt_ordinal = attempt, .context = 7 };
}
fn create(log: *Log) !*l.Ledger {
    const ledger = try t.allocator.create(l.Ledger);
    errdefer t.allocator.destroy(ledger);
    try ledger.initInto(7, log.sink());
    return ledger;
}
fn operation(ledger: *l.Ledger, attempt: u64, id: u64, parent: u64, kind: l.scheduler.ControlOperationKind, target: ?l.Handle, ending: bool) !void {
    try ledger.control(key(attempt), .{ .operation = .{ .operation_id = id, .parent_operation_id = parent, .kind = kind, .target = target, .result = if (ending) .success else null } });
}
fn publication() l.Publication {
    return .{ .key = .{ .role = .control, .ordinal = 1 }, .value = .{ .block = block, .batch_id = 19, .content_hash = @splat(3), .sequence = 23 } };
}
fn prepare(ledger: *l.Ledger, bind: bool) !void {
    try ledger.reconciliation(key(1), .{ .kind = .group_prepare, .handle = group, .bank_generation = 7, .voice_count = 1, .returned = true });
    try ledger.reconciliation(key(2), .{ .kind = .schedule_prepare, .command_count = 1 });
    try ledger.reconciliation(key(3), .{ .kind = .schedule_group_retain, .parent_attempt = 2, .handle = group, .command_id = 29, .ordinal = 0, .input_ordinal = 0, .references = 0, .references_after = 1, .returned = true });
    try operation(ledger, 4, 1, 0, .prepare, null, false);
    try ledger.control(key(5), .{ .prepare_horizon = .{ .operation_id = 1, .start = 64, .end = 128, .command_count = 1, .declared_phases = 1, .observation_only = false, .horizon = 0 } });
    try ledger.control(key(5), .{ .slot_scan = .{ .operation_id = 1, .first_slot = 0, .count = 1 } });
    try ledger.control(key(6), .{ .prepared = .{ .operation_id = 1, .block = block, .plan = plan, .batch_id = 19, .fence_index = 0, .fence_refs = 1, .plan_block_refs = 1, .existing_plan = false, .first_phase = 0, .phase_count = 1, .total_phases = 1 } });
    try operation(ledger, 7, 1, 0, .prepare, null, true);
    if (bind) try ledger.reconciliation(key(8), .{ .kind = .schedule_group_bind, .parent_attempt = 2, .handle = group, .block = block, .command_id = 29, .ordinal = 0, .input_ordinal = 0, .returned = true });
    try ledger.reconciliation(key(9), .{ .kind = .schedule_prepare, .parent_attempt = 2, .handle = block, .block = block, .command_count = 1, .returned = true });
}
fn finalSource() l.SourceFinal {
    return .{ .key = .{ .role = .control, .ordinal = 1 }, .value = .{ .group = .{ .index = group.index, .generation = group.generation }, .bank_generation = 7, .published = false } };
}
fn release(ledger: *l.Ledger, return_reference: bool) !void {
    try ledger.sourceFinal(finalSource());
    try releaseWithoutSourceFinal(ledger, return_reference);
}
fn releaseWithoutSourceFinal(ledger: *l.Ledger, return_reference: bool) !void {
    try ledger.reconciliation(key(10), .{ .kind = .schedule_release, .handle = block, .validation_state = .terminal, .terminal_state = .terminal, .invalidation_refs = 0, .queue_refs = 0 });
    if (return_reference) try ledger.reconciliation(key(11), .{ .kind = .schedule_group_return, .parent_attempt = 10, .handle = group, .block = block, .command_id = 29, .ordinal = 0, .input_ordinal = 0, .references = 1, .references_after = 0, .returned = true });
    try operation(ledger, 12, 2, 0, .acknowledge, block, false);
    try ledger.control(key(13), .{ .acknowledge_validation = .{ .operation_id = 2, .target = block, .state = .terminal, .generation = block.generation, .valid = true } });
    try ledger.control(key(14), .{ .acknowledge_terminal = .{ .operation_id = 2, .block = block, .state = .terminal, .invalidation_refs = 0, .queue_refs = 0, .eligible = true } });
    try ledger.control(key(15), .{ .slot_return = .{ .operation_id = 2, .block = block, .plan = plan, .plan_block_refs_before = 1, .plan_block_refs_after = 0 } });
    try operation(ledger, 16, 3, 2, .reap, plan, false);
    try ledger.control(key(17), .{ .plan_reap = .{ .operation_id = 3, .plan = plan, .fence_index = 0, .block_refs = 0, .intent_refs = 0, .transaction_refs = 0, .total_phases = 1, .cancelled = false, .executed_count = 1, .readers_cas_reached = true, .readers_cas_failure = null, .fence_refs_before = 1, .fence_refs_after = 0, .returned = true } });
    try operation(ledger, 18, 3, 2, .reap, plan, true);
    try operation(ledger, 19, 2, 0, .acknowledge, block, true);
    // Outer GroupPins/desired/lease proof accepts this action in integration.
    try ledger.reconciliation(key(20), .{ .kind = .group_release, .parent_attempt = 19, .handle = group, .bank_generation = 7, .returned = true });
}

test "lifetimes normal direct ownership closes with exact aggregate reservations" {
    var log: Log = .{};
    const ledger = try create(&log);
    defer t.allocator.destroy(ledger);
    try prepare(ledger, true);
    try ledger.publication(publication());
    try release(ledger, true);
    try ledger.finish();
    try t.expectEqual(@as(usize, 0), log.pending);
    try t.expectEqual(@as(usize, 1), log.bound);
    try t.expectEqual(@as(usize, 1), log.retired_blocks);
    try t.expectEqual(@as(usize, 1), log.retired_plans);
    try t.expectEqual(@as(usize, 1), log.retired_groups);
    try t.expect(log.peak >= 6 and log.work != 0);
}
test "lifetimes publication before preparation waits without fabricating ownership" {
    var log: Log = .{};
    const ledger = try create(&log);
    defer t.allocator.destroy(ledger);
    try ledger.publication(publication());
    try t.expectEqual(@as(usize, 1), log.pending);
    try t.expectEqual(@as(usize, 0), log.bound);
    try prepare(ledger, true);
    try t.expectEqual(@as(usize, 1), log.bound);
    try release(ledger, true);
    try ledger.finish();
}
test "lifetimes late publication holds bounded original Control order through retirement" {
    var log: Log = .{};
    const ledger = try create(&log);
    defer t.allocator.destroy(ledger);
    try prepare(ledger, true);
    try release(ledger, true);
    try t.expect(ledger.deferred_count != 0);
    try t.expectEqual(@as(usize, 0), log.retired_blocks);
    try ledger.publication(publication());
    try t.expectEqual(@as(usize, 0), ledger.deferred_count);
    try ledger.finish();
    try t.expectEqual(@as(usize, 0), log.pending);
}
test "lifetimes missing sorted command bind rejects preparation" {
    var log: Log = .{};
    const ledger = try create(&log);
    defer t.allocator.destroy(ledger);
    try t.expectError(error.MissingPreparation, prepare(ledger, false));
    try t.expect(ledger.failed);
}
test "lifetimes missing group reference return prevents slot retirement" {
    var log: Log = .{};
    const ledger = try create(&log);
    defer t.allocator.destroy(ledger);
    try prepare(ledger, true);
    try ledger.publication(publication());
    try t.expectError(error.MissingReturn, release(ledger, false));
    try t.expectEqual(@as(usize, 0), log.retired_blocks);
}
test "lifetimes no prelude seed or future group identity for retain" {
    var log: Log = .{};
    const ledger = try create(&log);
    defer t.allocator.destroy(ledger);
    try ledger.reconciliation(key(2), .{ .kind = .schedule_prepare, .command_count = 1 });
    try t.expectError(error.StaleReference, ledger.reconciliation(key(3), .{ .kind = .schedule_group_retain, .parent_attempt = 2, .handle = group, .command_id = 29, .input_ordinal = 0, .references = 0, .references_after = 1, .returned = true }));
}
test "lifetimes mismatched publication batch cannot authorize release" {
    var log: Log = .{};
    const ledger = try create(&log);
    defer t.allocator.destroy(ledger);
    try prepare(ledger, true);
    var bad = publication();
    bad.value.batch_id += 1;
    try t.expectError(error.InvalidEvidence, ledger.publication(bad));
    try t.expectEqual(@as(usize, 0), log.bound);
}
test "lifetimes duplicate publication and retired incarnation rejected" {
    var log: Log = .{};
    const ledger = try create(&log);
    defer t.allocator.destroy(ledger);
    try prepare(ledger, true);
    try ledger.publication(publication());
    try t.expectError(error.DuplicatePublication, ledger.publication(publication()));
    var second_log: Log = .{};
    const second = try create(&second_log);
    defer t.allocator.destroy(second);
    try prepare(second, true);
    try second.publication(publication());
    try release(second, true);
    try t.expectError(error.StaleReference, second.publication(publication()));
}
test "lifetimes aggregate capacity refusal poisons without hidden reservation" {
    var log: Log = .{ .limit = 0 };
    const ledger = try create(&log);
    defer t.allocator.destroy(ledger);
    try t.expectError(error.DependencyCapacity, ledger.publication(publication()));
    try t.expectEqual(@as(usize, 0), ledger.pending);
    try t.expect(ledger.failed);
    try t.expectError(error.Incomplete, ledger.finish());
}
test "lifetimes unproved retirement cut propagates instead of pretending EOF proof" {
    var log: Log = .{ .refuse_retirement = true };
    const ledger = try create(&log);
    defer t.allocator.destroy(ledger);
    try prepare(ledger, true);
    try ledger.publication(publication());
    try t.expectError(error.UnrepresentedCut, release(ledger, true));
    try t.expectEqual(@as(usize, 0), log.retired_blocks);
}
test "lifetimes prepared scan remains an explicit owner cut obligation" {
    var log: Log = .{ .reject_unrepresented_scan = true };
    const ledger = try create(&log);
    defer t.allocator.destroy(ledger);
    try prepare(ledger, true);
    try operation(ledger, 10, 2, 0, .reconcile, null, false);
    var scan: l.scheduler.ControlScan = .{ .operation_id = 2, .first_slot = 0, .count = 32 };
    scan.states[0] = @intFromEnum(l.scheduler.State.prepared);
    try t.expectError(error.UnrepresentedCut, ledger.control(key(11), .{ .slot_scan = scan }));
}
test "lifetimes missing terminal ownership cannot be repaired by finish" {
    var log: Log = .{};
    const ledger = try create(&log);
    defer t.allocator.destroy(ledger);
    try prepare(ledger, true);
    try t.expectError(error.MissingReturn, ledger.finish());
}
test "lifetimes delayed Control records cannot exceed fixed aggregate charged FIFO" {
    var log: Log = .{};
    const ledger = try create(&log);
    defer t.allocator.destroy(ledger);
    try prepare(ledger, true);
    try ledger.reconciliation(key(10), .{ .kind = .schedule_release, .handle = block, .validation_state = .terminal, .terminal_state = .terminal, .invalidation_refs = 0, .queue_refs = 0 });
    // Records remain unproved until the missing publication joins. Even
    // malformed deferred operations cannot grow uncharged host storage.
    for (1..l.slots) |i| try operation(ledger, @intCast(11 + i), @intCast(2 + i), 0, .reconcile, null, false);
    try t.expectEqual(l.slots, ledger.deferred_count);
    try t.expectEqual(ledger.pending, log.pending);
    try t.expectError(error.DependencyCapacity, operation(ledger, 100, 100, 0, .reconcile, null, false));
    try t.expect(ledger.failed);
}
test "lifetimes exact nested scheduler operation identity cannot be replaced" {
    var log: Log = .{};
    const ledger = try create(&log);
    defer t.allocator.destroy(ledger);
    try operation(ledger, 1, 1, 0, .reconcile, null, false);
    try t.expectError(error.InvalidEvidence, operation(ledger, 2, 2, 0, .reap, plan, false));
    try t.expectEqual(@as(usize, 1), ledger.pending);
}

test "lifetimes empty source polls require exact final false in either fact lane order" {
    for ([_]bool{ false, true }) |early| {
        var log: Log = .{};
        const ledger = try create(&log);
        defer t.allocator.destroy(ledger);
        if (early) try ledger.sourceFinal(finalSource());
        try prepare(ledger, true);
        try ledger.publication(publication());
        try ledger.sourceSwitchEmpty(key(10), group);
        try ledger.sourceSwitchEmpty(key(11), group);
        try t.expectEqual(@as(usize, 2), log.empty_source_polls);
        try releaseWithoutSourceFinal(ledger, true);
        if (!early) {
            try t.expectEqual(@as(usize, 0), log.retired_groups);
            try t.expectEqual(@as(usize, 1), ledger.deferred_count);
            try ledger.sourceFinal(finalSource());
        }
        try ledger.finish();
        try t.expectEqual(@as(usize, 0), log.pending);
        try t.expectEqual(@as(usize, 1), log.retired_groups);
    }
}
test "lifetimes source final missing true duplicate foreign and unfunded facts reject" {
    for (0..6) |bad| {
        var log: Log = .{};
        const ledger = try create(&log);
        defer t.allocator.destroy(ledger);
        try prepare(ledger, true);
        try ledger.publication(publication());
        try ledger.sourceSwitchEmpty(key(10), group);
        var fact = finalSource();
        switch (bad) {
            0 => {
                try releaseWithoutSourceFinal(ledger, true);
                try t.expectError(error.MissingReturn, ledger.finish());
            },
            1 => {
                fact.value.published = true;
                try ledger.sourceFinal(fact);
                try t.expectError(error.UnrepresentedCut, releaseWithoutSourceFinal(ledger, true));
            },
            2 => {
                try ledger.sourceFinal(fact);
                try t.expectError(error.DuplicatePublication, ledger.sourceFinal(fact));
            },
            3 => {
                fact.value.group.generation += 1;
                try t.expectError(error.StaleReference, ledger.sourceFinal(fact));
            },
            4 => {
                fact.key.ordinal = 2;
                try ledger.sourceFinal(fact);
                try t.expectError(error.StaleReference, releaseWithoutSourceFinal(ledger, true));
            },
            5 => {
                log.limit = log.pending;
                try t.expectError(error.DependencyCapacity, ledger.sourceFinal(fact));
            },
            else => unreachable,
        }
        try t.expectEqual(@as(usize, 0), log.retired_groups);
    }
}
test "lifetimes source empty poll cannot borrow preparation or survive stale group return" {
    var log: Log = .{};
    const ledger = try create(&log);
    defer t.allocator.destroy(ledger);
    try t.expectError(error.StaleReference, ledger.sourceSwitchEmpty(key(1), group));
    var second_log: Log = .{};
    const second = try create(&second_log);
    defer t.allocator.destroy(second);
    try prepare(second, true);
    try second.publication(publication());
    try release(second, true);
    try t.expectError(error.StaleReference, second.sourceSwitchEmpty(key(21), group));
}

fn terminalScan(state: u8) l.Reconciliation {
    var result: l.Reconciliation = .{ .kind = .terminal_scan, .first_slot = block.index, .scanned = 1 };
    result.states[0] = state;
    if (state == 6) result.handle = block;
    return result;
}
test "lifetimes terminal scan selects only prior Control ownership and defers actual publication" {
    var log: Log = .{};
    const ledger = try create(&log);
    defer t.allocator.destroy(ledger);
    try prepare(ledger, true);
    try ledger.reconciliation(key(10), terminalScan(3));
    try t.expectEqual(@as(usize, 0), log.terminal_reads);
    try ledger.publication(publication());
    try t.expectEqual(@as(usize, 1), log.terminal_reads);
    try t.expectEqual(block.generation, log.terminal_generation);
    try ledger.reconciliation(key(11), terminalScan(4));
    try t.expectEqual(@as(usize, 2), log.terminal_reads);
    // This prefix test intentionally retains live ownership; no EOF claim.
    try t.expect(log.pending != 0);
}
test "lifetimes terminal free follows actual Control slot return" {
    var log: Log = .{};
    const ledger = try create(&log);
    defer t.allocator.destroy(ledger);
    try prepare(ledger, true);
    try ledger.publication(publication());
    try release(ledger, true);
    try ledger.reconciliation(key(21), terminalScan(0));
    try t.expectEqual(@as(usize, 1), log.terminal_reads);
    try t.expectEqual(@as(u64, 0), log.terminal_generation);
    try ledger.finish();
}
test "lifetimes terminal scan cannot borrow later preparation or publication ownership" {
    var log: Log = .{};
    const ledger = try create(&log);
    defer t.allocator.destroy(ledger);
    try ledger.publication(publication());
    try t.expectError(error.MissingPreparation, ledger.reconciliation(key(1), terminalScan(3)));
}
test "lifetimes terminal scan rejects wrong terminal generation and premature free" {
    for ([_]bool{ false, true }) |wrong_generation| {
        var log: Log = .{};
        const ledger = try create(&log);
        defer t.allocator.destroy(ledger);
        try prepare(ledger, true);
        try ledger.publication(publication());
        var scan = terminalScan(if (wrong_generation) 6 else 0);
        if (wrong_generation) scan.handle.generation += 1;
        try t.expectError(if (wrong_generation) error.StaleReference else error.InvalidEvidence, ledger.reconciliation(key(10), scan));
    }
}
test "lifetimes terminal scan keeps prepared queued partial cuts rejected" {
    for ([_]u8{ 1, 2, 5 }) |state| {
        var log: Log = .{};
        const ledger = try create(&log);
        defer t.allocator.destroy(ledger);
        try prepare(ledger, true);
        try ledger.publication(publication());
        try t.expectError(error.UnrepresentedCut, ledger.reconciliation(key(10), terminalScan(state)));
    }
}

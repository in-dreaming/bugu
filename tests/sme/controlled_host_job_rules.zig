//! Bounded native job-state rule pass for one retained Service lifetime.
//! Native scalar pairs are matched to copied, actually reached typed facts.
//! This file imports neither public_causal_validation nor its admission path.
//! It supplies job constraints only. Initial Service/stream custody, raw clock
//! and source contents, other read families and final lifetime closure remain
//! separate obligations. EOF NEVER discharges a missing free-state upper.
const std = @import("std");
const N = @import("controlled_host_native_source.zig");
const P = N.P;
const State = N.observation.JobState;
const Site = N.native.Site;
pub const MAX_LIFETIMES = 512;
pub const Limits = struct {
    lifetimes: usize = MAX_LIFETIMES,
    reads: usize = N.max_pairs,
    tails: usize = N.max_pairs,
    edges: usize = P.MAX_EDGES,
    steps: u64 = P.MAX_STEPS,
};
const Stage = enum(u2) { queued, running, completed, free };
const Life = struct {
    slot: u16,
    job: u64,
    supply: usize,
    pairs: [4]?usize = @splat(null),
    next: ?usize = null,
};
const Read = struct { pair: usize, slot: u16, state: State, life: ?usize };
pub const Storage = struct {
    lives: [MAX_LIFETIMES]Life,
    reads: [N.max_pairs]Read,
    covered: [N.max_pairs]bool,
    edges: [P.MAX_EDGES]P.RuleEdge,
    tails: [N.max_pairs]N.TailObligation,
    initial: [N.max_pairs]N.TailObligation,
    selection_policy: [MAX_LIFETIMES]N.SelectionObligation,
};

pub fn derive(input: N.JobInput, storage: *Storage, limits: Limits) P.Error!N.JobDerivation {
    var pass = Pass{ .input = input, .storage = storage, .limits = limits };
    try pass.validateInput();
    @memset(storage.covered[0..input.pairs.len], false);
    try pass.indexLifetimes();
    try pass.acceptances();
    try pass.queries();
    try pass.worker();
    try pass.finishLifetimes();
    try pass.readCuts();
    for (input.pairs, 0..) |pair, i| {
        try pass.charge();
        if (isJobSite(pair.site) and !storage.covered[i]) return error.Corrupt;
    }
    return .{ .edges = storage.edges[0..pass.edge_count], .closed_tail_required = storage.tails[0..pass.tail_count], .initial_free_required = storage.initial[0..pass.initial_count], .selection_policy_required = storage.selection_policy[0..pass.selection_count], .covered_pairs = storage.covered[0..input.pairs.len], .work = pass.work };
}

pub fn isJobSite(site: Site) bool {
    return switch (site) {
        .service_job_queued,
        .service_worker_running,
        .service_worker_completed,
        .service_job_free,
        .service_worker_scan,
        .service_acceptance_scan,
        .service_readiness_job,
        => true,
        else => false,
    };
}

const Pass = struct {
    input: N.JobInput,
    storage: *Storage,
    limits: Limits,
    life_count: usize = 0,
    read_count: usize = 0,
    edge_count: usize = 0,
    tail_count: usize = 0,
    initial_count: usize = 0,
    selection_count: usize = 0,
    work: u64 = 0,

    fn charge(self: *Pass) P.Error!void {
        if (self.work >= self.limits.steps) return error.Exhausted;
        self.work += 1;
    }
    fn validateInput(self: *Pass) P.Error!void {
        const l = self.limits;
        if (l.lifetimes > MAX_LIFETIMES or l.reads > N.max_pairs or l.tails > N.max_pairs or l.edges > P.MAX_EDGES or l.steps > P.MAX_STEPS) return error.Exhausted;
        const in = self.input;
        if (in.pairs.len > N.max_pairs or in.worker.len > N.max_typed or in.supply.len > N.max_typed or in.acceptance.len > N.max_typed or in.queries.len > N.max_typed) return error.Exhausted;
        if (aliases(N.Pair, in.pairs, self.storage) or aliases(N.Worker, in.worker, self.storage) or aliases(N.Supply, in.supply, self.storage) or aliases(N.Acceptance, in.acceptance, self.storage) or aliases(N.Query, in.queries, self.storage)) return error.Corrupt;
        const identity = in.identity;
        if (identity.service == 0 or identity.runtime_generation == 0 or identity.initial_next_job == 0 or identity.job_slots != 48 or identity.stream_slots == 0 or identity.stream_slots > 64) return error.Corrupt;
        // Input decoding separately checks the complete original operation/node
        // grammar. These checks protect this pass's local coordinate assumptions.
        var last = [_]u64{ 0, 0, 0 };
        for (in.pairs) |p| {
            try self.charge();
            const r = @intFromEnum(p.before.role);
            if (p.operation == 0 or p.before.seq == 0 or p.after.role != p.before.role or p.after.seq <= p.before.seq or p.before.seq <= last[r]) return error.Corrupt;
            last[r] = p.before.seq;
            if (!isJobSite(p.site)) continue;
            if (p.index >= identity.job_slots) return error.Corrupt;
            const expected: P.Role = switch (p.site) {
                .service_worker_scan, .service_worker_running, .service_worker_completed => .worker,
                else => .control,
            };
            if (p.before.role != expected or p.after_value == null or p.after_value.? > 3) return error.Corrupt;
            if (stageOf(p.site)) |stage| {
                const state = stageState(stage);
                if (p.generation == 0 or p.before_value != @intFromEnum(state) or p.after_value != @intFromEnum(state)) return error.Corrupt;
            } else if (p.generation != 0 or p.before_value != null) return error.Corrupt;
        }
        // Local monotonicity is additional to the decoder's full ordinal proof.
        var worker_op: u64 = 0;
        var worker_ordinal: u64 = 0;
        for (in.worker) |v| {
            try self.charge();
            if (v.operation == 0 or v.operation < worker_op or v.ordinal == 0 or v.ordinal <= worker_ordinal) return error.Corrupt;
            worker_op = v.operation;
            worker_ordinal = v.ordinal;
        }
        for (in.supply) |s| {
            try self.charge();
            if (s.operation == 0 or s.ordinal == 0 or !self.validHandle(s.handle)) return error.Corrupt;
            if (s.read.descriptor) |d| {
                const required = N.readiness.bit(.request_cancel) | N.readiness.bit(.request_stopped) | N.readiness.bit(.request_failed) | N.readiness.bit(.request_pending) | N.readiness.bit(.request_ordinal);
                if (s.read.kind != .request or s.read.invokes_request or s.read.error_code != 0 or s.read.reached & required != required or s.read.cancel or s.read.stopped or s.read.failure_code != 0 or s.read.pending_job != null or s.read.job_slot == null or s.read.job_slot.? >= identity.job_slots or s.read.result_job != d.job or s.read.count == 0 or d.job == 0 or d.asset == 0 or d.generation != identity.runtime_generation) return error.Corrupt;
                if (s.read.ordinal > std.math.maxInt(u64) - @as(u64, s.read.count)) return error.Corrupt;
            } else if (s.read.job_slot != null or s.read.result_job != null or s.read.count != 0) return error.Corrupt;
        }
    }
    fn validHandle(self: *const Pass, handle: N.readiness.Handle) bool {
        return handle.index < self.input.identity.stream_slots and handle.generation != 0;
    }
    fn pair(self: *const Pass, life: Life, stage: Stage) P.Error!N.Pair {
        return self.input.pairs[life.pairs[@intFromEnum(stage)] orelse return error.UnsupportedWitness];
    }
    fn findLife(self: *Pass, slot: u64, job: u64) P.Error!usize {
        for (self.storage.lives[0..self.life_count], 0..) |life, i| {
            try self.charge();
            if (life.slot == slot and life.job == job) return i;
        }
        return error.Corrupt;
    }
    fn supply(self: *const Pass, life: Life) N.Supply {
        return self.input.supply[life.supply];
    }
    fn indexLifetimes(self: *Pass) P.Error!void {
        var expected_job = self.input.identity.initial_next_job;
        var latest = [_]?usize{null} ** 48;
        for (self.input.pairs, 0..) |p, pi| {
            try self.charge();
            if (p.site != .service_job_queued) continue;
            if (p.generation != expected_job or expected_job == std.math.maxInt(u64)) return error.Corrupt;
            expected_job += 1;
            if (self.life_count >= self.limits.lifetimes) return error.Exhausted;
            var found: ?usize = null;
            for (self.input.supply, 0..) |s, si| {
                try self.charge();
                const d = s.read.descriptor orelse continue;
                if (s.operation == p.operation and s.read.job_slot.? == p.index and d.job == p.generation) {
                    if (found != null) return error.Corrupt;
                    found = si;
                }
            }
            const si = found orelse return error.Corrupt;
            const slot: usize = @intCast(p.index);
            if (latest[slot]) |previous| self.storage.lives[previous].next = self.life_count;
            self.storage.lives[self.life_count] = .{ .slot = @intCast(slot), .job = p.generation, .supply = si };
            self.storage.lives[self.life_count].pairs[0] = pi;
            latest[slot] = self.life_count;
            self.life_count += 1;
            self.storage.covered[pi] = true;
        }
        for (self.input.supply, 0..) |s, si| {
            if (s.read.descriptor) |d| {
                const life = self.storage.lives[try self.findLife(s.read.job_slot.?, d.job)];
                if (life.supply != si) return error.Corrupt;
            }
        }
        for (self.input.pairs, 0..) |p, pi| {
            try self.charge();
            const stage = stageOf(p.site) orelse continue;
            if (stage == .queued) continue;
            const li = try self.findLife(p.index, p.generation);
            const st = @intFromEnum(stage);
            if (self.storage.lives[li].pairs[st] != null) return error.Corrupt;
            self.storage.lives[li].pairs[st] = pi;
        }
    }
    fn take(self: *Pass, site: Site, role: P.Role, operation: u64, index: u64, generation: u64) P.Error!usize {
        for (self.input.pairs, 0..) |p, i| {
            try self.charge();
            if (!self.storage.covered[i] and p.site == site and p.before.role == role and p.operation == operation and p.index == index and p.generation == generation) {
                self.storage.covered[i] = true;
                return i;
            }
        }
        return error.Corrupt;
    }
    fn read(self: *Pass, pi: usize, state: State, life: ?usize) P.Error!void {
        if (self.read_count >= self.limits.reads) return error.Exhausted;
        const p = self.input.pairs[pi];
        if (p.after_value != @intFromEnum(state) or (life == null and state != .free)) return error.Corrupt;
        self.storage.reads[self.read_count] = .{ .pair = pi, .slot = @intCast(p.index), .state = state, .life = life };
        self.read_count += 1;
    }
    /// Control owns both queue and free writes. Its exact same-role prefix fixes
    /// the lifetime; a descriptor is never borrowed from a future/reused slot.
    fn controlLife(self: *Pass, pi: usize, state: State) P.Error!?usize {
        const read_pair = self.input.pairs[pi];
        var latest: ?usize = null;
        for (self.storage.lives[0..self.life_count], 0..) |life, li| {
            try self.charge();
            if (life.slot != read_pair.index) continue;
            const queued = try self.pair(life, .queued);
            if (queued.after.seq < read_pair.before.seq) latest = li;
        }
        if (latest) |li| {
            const life = self.storage.lives[li];
            const freed_before = if (life.pairs[3]) |fi| self.input.pairs[fi].after.seq < read_pair.before.seq else false;
            if ((state == .free) != freed_before) return error.Corrupt;
        } else if (state != .free) return error.Corrupt;
        return latest;
    }
    fn safeIdentity(self: *Pass, life: Life, job: u64, handle: N.readiness.Handle, generation: u64, transport: u64) P.Error!void {
        const original = self.supply(life);
        const descriptor = original.read.descriptor.?;
        if (job != life.job or !N.sameHandle(handle, original.handle) or !self.validHandle(handle) or generation != descriptor.generation or transport != descriptor.transport_epoch) return error.Corrupt;
    }
    fn acceptances(self: *Pass) P.Error!void {
        var last_operation: u64 = 0;
        var last_ordinal: u64 = 0;
        var previous_end: u64 = 0;
        for (self.input.acceptance) |record| {
            try self.charge();
            const value = record.evidence;
            if (record.operation == 0 or record.operation < last_operation or record.ordinal == 0 or record.ordinal <= last_ordinal) return error.Corrupt;
            last_operation = record.operation;
            last_ordinal = record.ordinal;
            if (!value.representation_complete or value.job_slots != 48 or (value.scanned != 0 and value.scanned != 48)) return error.Corrupt;
            if (value.replay_mode) return error.UnsupportedSemanticFamily;
            for (value.states[value.scanned..], value.completed[value.scanned..]) |state, identity| {
                try self.charge();
                if (state != .free or !std.meta.eql(identity, N.observation.CompletedIdentity{})) return error.Corrupt;
            }
            var smallest: ?u64 = null;
            var selected_scan: ?usize = null;
            var last_scan: u64 = previous_end;
            for (value.states[0..value.scanned], 0..) |state, slot| {
                const pi = try self.take(.service_acceptance_scan, .control, record.operation, slot, 0);
                const p = self.input.pairs[pi];
                if (p.before.seq <= last_scan) return error.Corrupt;
                last_scan = p.after.seq;
                const li = try self.controlLife(pi, state);
                const identity = value.completed[slot];
                if (state == .completed) {
                    const life = self.storage.lives[li orelse return error.Corrupt];
                    try self.safeIdentity(life, identity.job, identity.handle, identity.generation, identity.transport_epoch);
                    if (smallest == null or identity.job < smallest.?) smallest = identity.job;
                } else if (!std.meta.eql(identity, N.observation.CompletedIdentity{})) return error.Corrupt;
                if (value.selected) |selected| {
                    if (selected.slot == slot) selected_scan = pi;
                }
                try self.read(pi, state, li);
            }
            previous_end = last_scan;
            if (value.selected) |selected| {
                if (selected.slot >= value.scanned or value.states[selected.slot] != .completed or smallest != selected.descriptor.job or value.completed[selected.slot].job != selected.descriptor.job) return error.Corrupt;
                const li = try self.findLife(selected.slot, selected.descriptor.job);
                const life = self.storage.lives[li];
                const original = self.supply(life);
                if (!N.sameHandle(original.handle, selected.handle) or !std.meta.eql(original.read.descriptor.?, selected.descriptor) or original.read.ordinal != selected.ordinal or original.read.count != selected.count) return error.Corrupt;
                if (value.effects.job_released) {
                    if (value.outcome != .accepted or value.error_code != 0) return error.Corrupt;
                    const accepted = value.accepted orelse return error.Corrupt;
                    const actual = value.actual_worker orelse return error.Corrupt;
                    if (actual.job != life.job or !N.sameHandle(accepted.handle, selected.handle) or accepted.input.payload != .worker or !std.meta.eql(actual, accepted.input.payload.worker)) return error.Corrupt;
                    const fi = try self.take(.service_job_free, .control, record.operation, selected.slot, life.job);
                    if (life.pairs[3] != fi or self.input.pairs[fi].before.seq <= last_scan) return error.Corrupt;
                    previous_end = self.input.pairs[fi].after.seq;
                    // Native acquire then free for this exact selected lifetime.
                    try self.emit(self.input.pairs[selected_scan.?].after, self.input.pairs[fi].before, 0x4a04);
                } else if (value.accepted != null) return error.Corrupt;
            } else {
                if (smallest != null or value.effects.job_released or value.accepted != null or value.actual_worker != null or value.publication != null) return error.Corrupt;
                if (value.scanned == 48 and (value.outcome != .no_completion or value.error_code != 0)) return error.Corrupt;
            }
        }
    }
    fn queries(self: *Pass) P.Error!void {
        var last_operation: u64 = 0;
        var last_ordinal: u64 = 0;
        var previous_end: u64 = 0;
        for (self.input.queries) |record| {
            try self.charge();
            const value = record.read;
            if (record.operation == 0 or record.operation < last_operation or record.ordinal == 0 or record.ordinal <= last_ordinal or !self.validHandle(record.key.handle)) return error.Corrupt;
            last_operation = record.operation;
            last_ordinal = record.ordinal;
            if (!value.representation_complete or (value.scanned == 0 and value.configured != 0) or (value.scanned != 0 and (value.scanned != 48 or value.configured != 48))) return error.Corrupt;
            if (value.replay_mode) return error.UnsupportedSemanticFamily;
            // Four states per byte; 0 and 48 are both byte-aligned. There are no
            // hidden observations in unused packed bytes.
            for (value.states[value.scanned / 4 ..]) |byte| {
                try self.charge();
                if (byte != 0) return error.Corrupt;
            }
            var last_scan = previous_end;
            for (0..value.scanned) |slot| {
                const state = value.state(slot);
                const pi = try self.take(.service_readiness_job, .control, record.operation, slot, 0);
                const p = self.input.pairs[pi];
                if (p.before.seq <= last_scan) return error.Corrupt;
                last_scan = p.after.seq;
                try self.read(pi, state, try self.controlLife(pi, state));
            }
            previous_end = last_scan;
            if (value.scanned != 0 and !value.has(.pending)) return error.Corrupt;
        }
    }
    fn worker(self: *Pass) P.Error!void {
        var last_selected = [_]?usize{null} ** 48;
        var queued = [_]?usize{null} ** 48;
        var operation: u64 = 0;
        var scanned: usize = 0;
        var selected: ?usize = null;
        var clocks: u8 = 0;
        var completed = false;
        var idle = false;
        var last_scalar: u64 = 0;
        for (self.input.worker) |record| {
            try self.charge();
            if (record.operation != operation) {
                if (operation != 0 and !idle) return error.Corrupt;
                operation = record.operation;
                scanned = 0;
                selected = null;
                clocks = 0;
                completed = false;
                idle = false;
                queued = @splat(null);
            } else if (idle) return error.Corrupt;
            switch (record.value) {
                .scan => |value| {
                    if (selected != null or value.index != scanned or scanned >= 48 or value.state == .running) return error.Corrupt;
                    const pi = try self.take(.service_worker_scan, .worker, operation, value.index, 0);
                    const p = self.input.pairs[pi];
                    if (p.before.seq <= last_scalar) return error.Corrupt;
                    last_scalar = p.after.seq;
                    var li: ?usize = null;
                    if (value.state == .queued) {
                        li = try self.findLife(value.index, value.job);
                        const life = self.storage.lives[li.?];
                        try self.safeIdentity(life, value.job, value.handle, value.generation, value.transport_epoch);
                        if (last_selected[value.index]) |prior| if (self.storage.lives[prior].job >= life.job) return error.Corrupt;
                        queued[value.index] = li;
                    } else {
                        if (value.job != 0 or value.handle.index != 0 or value.handle.generation != 0 or value.generation != 0 or value.transport_epoch != 0) return error.Corrupt;
                        li = last_selected[value.index];
                        if (value.state != .free and li == null) return error.Corrupt;
                    }
                    try self.read(pi, value.state, li);
                    scanned += 1;
                },
                .selected => |value| {
                    if (selected != null or scanned != 48 or value.slot >= 48 or value.job == 0) return error.Corrupt;
                    const li = queued[value.slot] orelse return error.Corrupt;
                    const life = self.storage.lives[li];
                    if (life.job != value.job) return error.Corrupt;
                    const pi = try self.take(.service_worker_running, .worker, operation, value.slot, value.job);
                    if (life.pairs[1] != pi or self.input.pairs[pi].before.seq <= last_scalar) return error.Corrupt;
                    last_scalar = self.input.pairs[pi].after.seq;
                    selected = li;
                    last_selected[value.slot] = li;
                    // The native selection orders priority, realize_frame, then
                    // job. This input binds selected membership only: priority
                    // lives in the original stream options, outside this pass.
                    if (self.selection_count >= self.limits.lifetimes) return error.Exhausted;
                    self.storage.selection_policy[self.selection_count] = .{
                        .slot = value.slot,
                        .job = value.job,
                        .operation = operation,
                        .running_before = self.input.pairs[pi].before,
                    };
                    self.selection_count += 1;
                },
                .clock => |value| {
                    const li = selected orelse return error.Corrupt;
                    if (value.job != self.storage.lives[li].job or completed or (!value.available and value.value != 0)) return error.Corrupt;
                    switch (value.stage) {
                        .begin => {
                            if (clocks != 0) return error.Corrupt;
                            clocks = 1;
                        },
                        .end => {
                            if (clocks != 1) return error.Corrupt;
                            clocks = 2;
                        },
                    }
                    // Raw external value/error equivalence belongs to its pass.
                },
                .source_read => |value| {
                    const li = selected orelse return error.Corrupt;
                    const original = self.supply(self.storage.lives[li]);
                    if (clocks != 1 or completed or value.asset != original.read.descriptor.?.asset or value.slot != original.handle.index or value.generation != original.handle.generation or value.length == 0 or value.offset > std.math.maxInt(u64) - @as(u64, value.length)) return error.Corrupt;
                    // Source range/hash/error/content custody remains uncovered.
                },
                .completed => |value| {
                    const li = selected orelse return error.Corrupt;
                    const life = self.storage.lives[li];
                    if (completed or clocks != 2 or value.slot != life.slot or value.job != life.job) return error.Corrupt;
                    const pi = try self.take(.service_worker_completed, .worker, operation, value.slot, value.job);
                    if (life.pairs[2] != pi or self.input.pairs[pi].before.seq <= last_scalar) return error.Corrupt;
                    last_scalar = self.input.pairs[pi].after.seq;
                    completed = true;
                },
                .idle => |value| {
                    if (scanned != 48 or value.job != (if (selected) |li| self.storage.lives[li].job else @as(u64, 0)) or (selected != null and !completed)) return error.Corrupt;
                    if (selected == null) for (queued) |li| if (li != null) return error.Corrupt;
                    // Exact claim/idle pairing is independently derived by the
                    // holder pass. Do not mark those scalar pairs covered here.
                    idle = true;
                },
            }
        }
        if (operation != 0 and !idle) return error.Corrupt;
    }
    fn finishLifetimes(self: *Pass) P.Error!void {
        for (self.storage.lives[0..self.life_count], 0..) |life, li| {
            try self.charge();
            const queued = try self.pair(life, .queued);
            const running = try self.pair(life, .running);
            const completed = try self.pair(life, .completed);
            const freed = try self.pair(life, .free);
            if (running.operation != completed.operation or running.after.seq >= completed.before.seq or queued.after.seq >= freed.before.seq) return error.Corrupt;
            try self.emit(queued.after, running.before, 0x4a01);
            try self.emit(running.after, completed.before, 0x4a02);
            try self.emit(completed.after, freed.before, 0x4a03);
            if (life.next) |next| {
                const next_queue = try self.pair(self.storage.lives[next], .queued);
                if (freed.after.seq >= next_queue.before.seq) return error.Corrupt;
                try self.emit(freed.after, next_queue.before, 0x4a05);
            }
            // A live stream also owns at most one pending job, even when the
            // next request chooses a different free job slot.
            const own = self.supply(life).handle;
            for (self.storage.lives[0..li]) |prior| {
                try self.charge();
                if (!N.sameHandle(self.supply(prior).handle, own)) continue;
                const prior_free = try self.pair(prior, .free);
                if (prior_free.after.seq >= queued.before.seq) return error.Corrupt;
            }
        }
    }
    fn readCuts(self: *Pass) P.Error!void {
        for (self.storage.reads[0..self.read_count]) |value| {
            try self.charge();
            const read_pair = self.input.pairs[value.pair];
            var upper: ?N.Pair = null;
            var job: u64 = 0;
            if (value.life) |li| {
                const life = self.storage.lives[li];
                job = life.job;
                const lower = try self.pair(life, stateStage(value.state));
                try self.emit(lower.after, read_pair.before, 0x4a10);
                upper = switch (value.state) {
                    .queued => try self.pair(life, .running),
                    .running => try self.pair(life, .completed),
                    .completed => try self.pair(life, .free),
                    .free => if (life.next) |next| try self.pair(self.storage.lives[next], .queued) else null,
                };
            } else {
                if (value.state != .free) return error.Corrupt;
                // Retain the initial-free lower as an explicit actual Service
                // birth obligation. Neither initial bytes nor EOF grants it.
                if (self.initial_count >= self.limits.tails) return error.Exhausted;
                self.storage.initial[self.initial_count] = .{ .slot = value.slot, .job = 0, .read_after = read_pair.after };
                self.initial_count += 1;
                for (self.storage.lives[0..self.life_count]) |life| {
                    try self.charge();
                    if (life.slot == value.slot) {
                        upper = try self.pair(life, .queued);
                        break;
                    }
                }
            }
            if (upper) |next| {
                try self.emit(read_pair.after, next.before, 0x4a11);
            } else {
                if (value.state != .free) return error.UnsupportedWitness;
                if (self.tail_count >= self.limits.tails) return error.Exhausted;
                self.storage.tails[self.tail_count] = .{ .slot = value.slot, .job = job, .read_after = read_pair.after };
                self.tail_count += 1;
            }
        }
    }
    fn emit(self: *Pass, source: P.Coord, target: P.Coord, reason: u64) P.Error!void {
        try self.charge();
        if (source.role == target.role and source.seq >= target.seq) return error.Corrupt;
        if (self.edge_count >= self.limits.edges) return error.Exhausted;
        self.storage.edges[self.edge_count] = .{ .source = source, .target = target, .reason = reason };
        self.edge_count += 1;
    }
};

fn stageOf(site: Site) ?Stage {
    return switch (site) {
        .service_job_queued => .queued,
        .service_worker_running => .running,
        .service_worker_completed => .completed,
        .service_job_free => .free,
        else => null,
    };
}
fn stageState(stage: Stage) State {
    return switch (stage) {
        .queued => .queued,
        .running => .running,
        .completed => .completed,
        .free => .free,
    };
}
fn stateStage(state: State) Stage {
    return switch (state) {
        .queued => .queued,
        .running => .running,
        .completed => .completed,
        .free => .free,
    };
}

fn aliases(comptime T: type, values: []const T, storage: *Storage) bool {
    if (values.len == 0) return false;
    const begin = @intFromPtr(values.ptr);
    const size = std.math.mul(usize, values.len, @sizeOf(T)) catch return true;
    const end = std.math.add(usize, begin, size) catch return true;
    const target = @intFromPtr(storage);
    const target_end = std.math.add(usize, target, @sizeOf(Storage)) catch return true;
    return begin < target_end and target < end;
}

test "native initial-free scans retain every absent upper as an unresolved lifetime obligation" {
    const storage = try std.testing.allocator.create(Storage);
    defer std.testing.allocator.destroy(storage);
    var pairs: [48]N.Pair = undefined;
    var worker_facts: [49]N.Worker = undefined;
    for (&pairs, worker_facts[0..48], 0..) |*p, *w, slot| {
        p.* = .{
            .before = .{ .role = .worker, .seq = 2 + slot * 2 },
            .after = .{ .role = .worker, .seq = 3 + slot * 2 },
            .operation = 1,
            .site = .service_worker_scan,
            .index = slot,
            .generation = 0,
            .before_value = null,
            .after_value = @intFromEnum(State.free),
        };
        w.* = .{ .operation = 1, .ordinal = slot + 1, .value = .{ .scan = .{ .index = @intCast(slot), .state = .free } } };
    }
    worker_facts[48] = .{ .operation = 1, .ordinal = 49, .value = .{ .idle = .{ .job = 0 } } };
    const input = N.JobInput{
        .identity = .{ .service = 1, .runtime_generation = 1, .job_slots = 48, .stream_slots = 48, .initial_next_job = 1 },
        .pairs = &pairs,
        .worker = &worker_facts,
        .supply = &.{},
        .acceptance = &.{},
        .queries = &.{},
    };
    const result = try derive(input, storage, .{});
    try std.testing.expectEqual(@as(usize, 0), result.edges.len);
    try std.testing.expectEqual(@as(usize, 48), result.closed_tail_required.len);
    try std.testing.expectEqual(@as(usize, 48), result.initial_free_required.len);
    try std.testing.expectEqual(@as(usize, 0), result.selection_policy_required.len);
    for (result.closed_tail_required, result.covered_pairs, 0..) |tail, covered, slot| {
        try std.testing.expect(covered);
        try std.testing.expectEqual(@as(u16, @intCast(slot)), tail.slot);
        try std.testing.expectEqual(@as(u64, 0), tail.job);
        try std.testing.expectEqualDeep(pairs[slot].after, tail.read_after);
        try std.testing.expectEqualDeep(tail, result.initial_free_required[slot]);
    }
    var missing = input;
    missing.worker = worker_facts[0..48];
    try std.testing.expectError(error.Corrupt, derive(missing, storage, .{}));
    try std.testing.expectError(error.Exhausted, derive(input, storage, .{ .tails = 47 }));

    // An output arena cannot also hold immutable original input. Rejection is
    // before coverage clearing or any other output write; preserve exact bytes.
    const aliased_pair: *N.Pair = @ptrCast(@alignCast(&storage.edges));
    @memset(std.mem.asBytes(aliased_pair), 0);
    aliased_pair.* = pairs[0];
    const before_alias = std.mem.asBytes(aliased_pair).*;
    const aliased_many: [*]const N.Pair = @ptrCast(aliased_pair);
    var aliased = input;
    aliased.pairs = aliased_many[0..1];
    try std.testing.expectError(error.Corrupt, derive(aliased, storage, .{}));
    try std.testing.expectEqualSlices(u8, &before_alias, std.mem.asBytes(aliased_pair));
}

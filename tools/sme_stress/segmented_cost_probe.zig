//! Independent segmented diagnostic probe, NOT TASK022/RT qualification.
//! Only generated overlay modules use the compile-time gated observer.
//! External raw wire: 8192 calibration u64 LE, N control u64 LE, N render u64 LE.
//! Internal wire: 32 bytes: run/sequence/ns u64 LE; scope,operation,stage,u8=0;
//! frame_count u32 LE. Receipt wire: 128 bytes, explicit LE, zero reserved tail.
const std = @import("std");
const builtin = @import("builtin");
const audio = @import("bugu_audio");
const segmented = @import("sme-segmented-observer");
const source = @import("sme-early-bank-fixture");
const music = audio.music;
const profiling = music.StressProfilingV1;
const device = audio.device;
const Sha = std.crypto.hash.sha2.Sha256;
const calibration_count = 8192;
const internal_cap = 8 * 1024 * 1024;
const receipt_cap = 4 * 1024 * 1024;
const diagnostic_trace_cap = 8 * 1024 * 1024;
const diagnostic_allocation_cap = 1024 * 1024;
const diagnostic_budget = 512 * 1024 * 1024;
const quantum = 256;
const Condition = enum { A, B, C, D };
const Phase = enum { qualification, formal };
const Stage = enum(u8) { setup, warmup, measured, cleanup };
const Options = struct {
    condition: Condition,
    phase: Phase,
    run_id: u64,
    bank: []const u8,
    bank_hash: [32]u8,
    out: []const u8,
    retain_diagnostic_wire: bool = false,
    controlled_timing: bool = false,
    fn enabled(self: Options) bool {
        return self.condition == .B or self.condition == .D;
    }
    fn cpuObserver(self: Options) bool {
        return self.controlled_timing; // Outer thread-CPU observation is ON in all four cells.
    }
    fn gated(self: Options) bool {
        if (self.controlled_timing) return false;
        return self.condition == .C or self.condition == .D;
    }
    fn warmup(self: Options) usize {
        return if (self.phase == .formal) 1024 else 128;
    }
    fn measured(self: Options) usize {
        return if (self.phase == .formal) 32768 else 4096;
    }
};

// Single-threaded harness accounting, not a production allocator or hidden
// runtime mutation. The same wrapper is used in all four conditions.
const Tracked = struct {
    child: std.mem.Allocator,
    // Counts only requests routed through this supplied allocator, not C/OS
    // allocation or unrelated allocator instances.
    calls: u64 = 0,
    live: usize = 0,
    peak: usize = 0,
    measuring: bool = false,
    measured_peak: usize = 0,
    limit: ?usize = null,
    budget_exhausted: bool = false,
    fn permits(self: *Tracked, old: usize, new: usize) bool {
        const limit = self.limit orelse return true;
        const retained = self.live - old;
        if (retained > limit or new > limit - retained) {
            self.budget_exhausted = true;
            return false;
        }
        return true;
    }
    fn allocator(self: *Tracked) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn grow(self: *Tracked, old: usize, new: usize) void {
        self.live = self.live - old + new;
        self.peak = @max(self.peak, self.live);
        if (self.measuring) self.measured_peak = @max(self.measured_peak, self.live);
    }
    fn alloc(raw: *anyopaque, n: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Tracked = @ptrCast(@alignCast(raw));
        self.calls += 1;
        if (!self.permits(0, n)) return null;
        const result = self.child.rawAlloc(n, alignment, ra) orelse return null;
        self.grow(0, n);
        return result;
    }
    fn resize(raw: *anyopaque, mem: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) bool {
        const self: *Tracked = @ptrCast(@alignCast(raw));
        self.calls += 1;
        if (!self.permits(mem.len, n)) return false;
        if (!self.child.rawResize(mem, alignment, n, ra)) return false;
        self.grow(mem.len, n);
        return true;
    }
    fn remap(raw: *anyopaque, mem: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *Tracked = @ptrCast(@alignCast(raw));
        self.calls += 1;
        if (!self.permits(mem.len, n)) return null;
        const result = self.child.rawRemap(mem, alignment, n, ra) orelse return null;
        self.grow(mem.len, n);
        return result;
    }
    fn free(raw: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Tracked = @ptrCast(@alignCast(raw));
        self.calls += 1;
        self.child.rawFree(mem, alignment, ra);
        self.grow(mem.len, 0);
    }
};
fn put(comptime T: type, out: []u8, at: usize, value: T) void {
    std.mem.writeInt(T, out[at..][0..@sizeOf(T)], value, .little);
}
fn digest(bytes: []const u8) [32]u8 {
    var result: [32]u8 = undefined;
    Sha.hash(bytes, &result, .{});
    return result;
}
fn elapsed(clock: music.trace.metrics.Clock, before: u64) !u64 {
    const after = try clock.now();
    if (after <= before) return error.InvalidClockDelta;
    return after - before;
}

// Linux-only diagnostic observer; never falls back to a different clock.
fn threadCpuNow() !u64 {
    var ts: std.os.linux.timespec = undefined;
    if (std.os.linux.clock_gettime(.THREAD_CPUTIME_ID, &ts) != 0 or ts.sec < 0 or ts.nsec < 0 or ts.nsec >= std.time.ns_per_s) return error.ThreadCpuClockFailure;
    const value: u128 = @as(u128, @intCast(ts.sec)) * std.time.ns_per_s + @as(u128, @intCast(ts.nsec));
    if (value > std.math.maxInt(u64)) return error.ThreadCpuClockFailure;
    return @intCast(value);
}
fn cpuDelta(before: u64, after: u64) !u64 {
    if (after < before) return error.ThreadCpuClockReversed;
    return after - before; // Zero is an actual valid CPU-clock observation.
}

const Probe = struct {
    allocator: std.mem.Allocator,
    tracked: *Tracked,
    opt: Options,
    io: std.Io,
    control: ?*audio.ControlRuntime = null,
    renderer: ?*audio.RuntimeRenderer = null,
    owner: ?*music.MusicRuntime = null,
    standalone: ?*device.RuntimeFixedQuantumAdapter = null,
    backend: ?*device.RuntimeOfflineBackend = null,
    negotiated: device.NegotiatedOutput,
    pcm: *[quantum * 2]f32,
    scratch: *[device.max_pending_samples]f32,
    drain_scratch: []profiling.Sample,
    durations: []u64,
    cpu_durations: []u64,
    segmented_storage: []u8,
    first_measured_render_ordinal: ?u64 = null,
    cpu_calibration_written: usize = 0,
    cpu_control_written: usize = 0,
    cpu_render_written: usize = 0,
    internal: []u8,
    internal_len: usize = 0,
    receipts: []u8,
    receipt_len: usize = 0,
    diagnostic_trace: []u8,
    diagnostic_trace_len: usize = 0,
    diagnostic_trace_records: u64 = 0,
    diagnostic_allocations: []u8,
    diagnostic_allocation_len: usize = 0,
    // Location of the drain observation, NOT record occurrence/retirement time.
    diagnostic_iteration: u32 = std.math.maxInt(u32),
    semantic: Sha = Sha.init(.{}),
    bank_hash: [32]u8,
    trace_inputs: []music.trace.Input,
    trace_schedule: []music.trace.ScheduleEntry,
    trace_hash: Sha = Sha.init(.{}),
    trace_input_next: u64 = 0,
    trace_schedule_next: u64 = 0,
    trace_contract: ?[]const u8 = null,
    trace_live_capture: ?[]const u8 = null,
    status_seen: bool = false,
    status_inputs_dropped: u64 = 0,
    status_schedule_dropped: u64 = 0,
    status_observations_dropped: u64 = 0,
    status_counter_exhausted: bool = false,
    bank: ?music.MusicBankRefV1 = null,
    pending: ?music.MusicRequestTicketV1 = null,
    expected_state: ?@TypeOf(source.state_calm) = null,
    executed_state_checks: u64 = 0,
    accepted: bool = false,
    executed: bool = false,
    requests: u64 = 0,
    retained: [3]u64 = .{ 0, 0, 0 },
    scope_sums: [3]u64 = .{ 0, 0, 0 },
    scope_max: [3]u64 = .{ 0, 0, 0 },
    operation_counts: [8]u64 = @splat(0),
    last_profile: ?profiling.Drain = null,
    stage: Stage = .setup,
    calibration_written: usize = 0,
    measured_written: usize = 0,
    cleanup_verified: bool = false,
    cleanup_leases: u64 = 0,
    cleanup_instances: u64 = 0,
    render_calls: u64 = 0,
    control_calls: u64 = 0,
    control_allocator_calls: u64 = 0,
    control_allocator_calls_max: u64 = 0,
    control_quanta_with_allocator_calls: u64 = 0,
    render_allocator_calls: u64 = 0,
    measured_start_live_bytes: usize = 0,
    measured_end_live_bytes: usize = 0,

    fn create(a: std.mem.Allocator, tracked: *Tracked, io: std.Io, opt: Options) !*Probe {
        const diagnostic_trace: []u8 = if (opt.retain_diagnostic_wire) try a.alloc(u8, diagnostic_trace_cap) else &.{};
        errdefer a.free(diagnostic_trace);
        const diagnostic_allocations: []u8 = if (opt.retain_diagnostic_wire) try a.alloc(u8, diagnostic_allocation_cap) else &.{};
        errdefer a.free(diagnostic_allocations);
        @memset(diagnostic_trace, 0);
        @memset(diagnostic_allocations, 0);
        const cpu_durations: []u64 = if (opt.controlled_timing) try a.alloc(u64, calibration_count + 2 * opt.measured()) else &.{};
        errdefer a.free(cpu_durations);
        @memset(cpu_durations, 0);
        // Volatile stores guarantee identical page touching in observer-off
        // cells too; the zero-filled off buffer is never reported as samples.
        var page: usize = 0;
        while (page < cpu_durations.len) : (page += 512) {
            const touched: *volatile u64 = &cpu_durations[page];
            touched.* = 0;
        }
        if (cpu_durations.len != 0) {
            const touched: *volatile u64 = &cpu_durations[cpu_durations.len - 1];
            touched.* = 0;
        }
        const segmented_storage = try a.alloc(u8, segmented.capacity);
        errdefer a.free(segmented_storage);
        @memset(segmented_storage, 0);
        var segmented_page: usize = 0;
        while (segmented_page < segmented_storage.len) : (segmented_page += 4096) {
            const touched: *volatile u8 = &segmented_storage[segmented_page];
            touched.* = 0;
        }
        const touched_last: *volatile u8 = &segmented_storage[segmented_storage.len - 1];
        touched_last.* = 0;
        try segmented.attach(segmented_storage, opt.run_id, opt.enabled());
        const self = try a.create(Probe);
        // An allocation error before runtime construction owns no live runtime.
        // The dedicated process exits rather than publishing a complete report.
        const pcm = try a.create([quantum * 2]f32);
        const scratch = try a.create([device.max_pending_samples]f32);
        const drain_scratch = try a.alloc(profiling.Sample, 64);
        const durations = try a.alloc(u64, calibration_count + 2 * opt.measured());
        const internal = try a.alloc(u8, internal_cap);
        const receipts = try a.alloc(u8, receipt_cap);
        const trace_inputs = try a.alloc(music.trace.Input, 4096);
        const trace_schedule = try a.alloc(music.trace.ScheduleEntry, 4096);
        @memset(std.mem.sliceAsBytes(trace_inputs), 0);
        @memset(std.mem.sliceAsBytes(trace_schedule), 0);
        @memset(pcm, 0);
        @memset(scratch, 0);
        @memset(durations, 0);
        @memset(internal, 0);
        @memset(receipts, 0);
        @memset(std.mem.sliceAsBytes(drain_scratch), 0);
        self.* = .{ .allocator = a, .tracked = tracked, .io = io, .opt = opt, .negotiated = try device.NegotiatedOutput.prepare(.{}, &.{ .fl, .fr }, &.{ .fl, .fr }), .pcm = pcm, .scratch = scratch, .drain_scratch = drain_scratch, .durations = durations, .cpu_durations = cpu_durations, .segmented_storage = segmented_storage, .internal = internal, .receipts = receipts, .bank_hash = opt.bank_hash, .trace_inputs = trace_inputs, .trace_schedule = trace_schedule, .diagnostic_trace = diagnostic_trace, .diagnostic_allocations = diagnostic_allocations };
        return self;
    }
    fn destroyStorage(self: *Probe) void {
        std.debug.assert(self.cleanup_verified and self.owner == null and self.renderer == null and self.control == null);
        const a = self.allocator;
        a.destroy(self.pcm);
        a.destroy(self.scratch);
        a.free(self.drain_scratch);
        a.free(self.durations);
        a.free(self.cpu_durations);
        a.free(self.segmented_storage);
        a.free(self.internal);
        a.free(self.receipts);
        a.free(self.trace_inputs);
        a.free(self.trace_schedule);
        a.free(self.diagnostic_trace);
        a.free(self.diagnostic_allocations);
        a.destroy(self);
    }
    fn adapter(self: *Probe) *device.RuntimeFixedQuantumAdapter {
        return if (self.backend) |b| &b.adapter else self.standalone.?;
    }
    fn request(self: *Probe, ticket: music.MusicRequestTicketV1, expected_state: @TypeOf(source.state_calm)) !void {
        if (self.pending != null and (!self.accepted or !self.executed)) return error.PreviousRequestIncomplete;
        self.pending = ticket;
        self.expected_state = expected_state;
        self.accepted = false;
        self.executed = false;
        self.requests += 1;
    }
    fn collectReceipts(self: *Probe) !void {
        while (try self.owner.?.pollReceiptV1()) |r| {
            if (self.pending == null or !std.meta.eql(self.pending.?, r.ticket)) return error.UnexpectedReceipt;
            if (self.receipt_len + 128 > self.receipts.len) return error.ReceiptCapacity;
            const bytes = self.receipts[self.receipt_len..][0..128];
            @memset(bytes, 0);
            put(u16, bytes, 0, r.version);
            put(u64, bytes, 8, r.ticket.context);
            put(u64, bytes, 16, r.ticket.request_id);
            put(u64, bytes, 24, r.ticket.bank.context);
            put(u64, bytes, 32, @bitCast(r.ticket.bank.handle));
            put(u64, bytes, 40, r.ticket.bank.asset_generation);
            switch (r.event) {
                .accepted => |v| {
                    if (self.accepted or self.executed) return error.DuplicateReceipt;
                    self.accepted = true;
                    bytes[2] = 1;
                    put(u64, bytes, 48, v.control_tick);
                    put(u64, bytes, 56, v.render_frame);
                },
                .terminal => |terminal| switch (terminal) {
                    .executed => |v| {
                        if (!self.accepted or self.executed or v.outcome != .executed) return error.InvalidTerminal;
                        // Receipt is collected after the real Control tick
                        // publishes its owned committed-state snapshot. A
                        // matching receipt alone is not a state-selection oracle.
                        const snapshot = try self.owner.?.snapshotV1();
                        if (self.expected_state == null or snapshot.committed_state != self.expected_state.?) return error.WrongCommittedState;
                        self.executed_state_checks = try std.math.add(u64, self.executed_state_checks, 1);
                        self.executed = true;
                        bytes[2] = 2;
                        put(u64, bytes, 48, v.effective_frame);
                        put(u64, bytes, 56, v.token.context.value());
                        put(u64, bytes, 64, v.token.transport_epoch.value());
                        put(u64, bytes, 72, v.token.plan_id.value());
                        put(u64, bytes, 80, v.token.plan_epoch.value());
                        put(u64, bytes, 88, v.token.phase_id.value());
                        put(u64, bytes, 96, v.token.asset_generation.value());
                    },
                    else => return error.UnexpectedTerminal,
                },
            }
            self.semantic.update("receipt-v1");
            self.semantic.update(bytes);
            self.receipt_len += 128;
        }
    }
    fn collectProfile(self: *Probe) !void {
        var bounded: usize = 0;
        while (true) {
            const read = try self.owner.?.drainProfilingV1(self.drain_scratch);
            self.last_profile = read;
            for (self.drain_scratch[0..read.written]) |sample| {
                if (!self.opt.enabled() or sample.run_id != self.opt.run_id or sample.nanos == 0) return error.InvalidProfileSample;
                const scope = @intFromEnum(sample.scope);
                if (scope >= self.retained.len or sample.sequence != self.retained[scope]) return error.ProfileSequence;
                const expected_scope: profiling.Scope = switch (sample.operation) {
                    .render, .shutdown_render => .render,
                    .integrated_tick, .live_tick, .chronology_tick => .control,
                    .planner_start, .planner_transition, .planner_pcm => .planner,
                };
                if (sample.scope != expected_scope) return error.InvalidProfileOperationScope;
                if ((sample.scope == .render and sample.frame_count == 0) or
                    (sample.scope != .render and sample.frame_count != 0)) return error.InvalidProfileFrames;
                self.retained[scope] = try std.math.add(u64, self.retained[scope], 1);
                self.scope_sums[scope] = try std.math.add(u64, self.scope_sums[scope], sample.nanos);
                self.scope_max[scope] = @max(self.scope_max[scope], sample.nanos);
                const op = @intFromEnum(sample.operation);
                self.operation_counts[op] = try std.math.add(u64, self.operation_counts[op], 1);
                if (self.internal_len + 32 > self.internal.len) return error.InternalCapacity;
                const bytes = self.internal[self.internal_len..][0..32];
                @memset(bytes, 0);
                put(u64, bytes, 0, sample.run_id);
                put(u64, bytes, 8, sample.sequence);
                put(u64, bytes, 16, sample.nanos);
                bytes[24] = @intFromEnum(sample.scope);
                bytes[25] = @intFromEnum(sample.operation);
                bytes[26] = @intFromEnum(self.stage);
                put(u32, bytes, 28, sample.frame_count);
                self.internal_len += 32;
            }
            bounded += read.written;
            if (bounded > 3 * profiling.capacity) return error.UnboundedProfileDrain;
            if (read.written == 0) break;
        }
        const read = self.last_profile.?;
        const readings = [_]profiling.Reading{ read.render, read.control, read.planner };
        for (readings, 0..) |value, i| {
            if (value.pending != 0 or value.lost != 0 or value.samples != self.retained[i]) return error.ProfileLoss;
            if (value.total_nanos != self.scope_sums[i] or value.max_nanos != self.scope_max[i]) return error.ProfileAggregateMismatch;
            if (self.opt.enabled()) {
                if (value.status != .valid) return error.InvalidProfiling;
            } else if (value.status != .disabled or value.samples != 0) return error.UnexpectedProfiling;
        }
    }
    // Diagnostic envelope v1: u16 version, u8 type, u8 stage, u32
    // stage-local drain iteration (0xffffffff outside workload), u64 per-type
    // ordinal, u32 payload bytes, u32 zero. Canonical payload is unchanged.
    fn retainTrace(self: *Probe, record_type: u8, ordinal: u64, wire: []const u8) !void {
        if (!self.opt.retain_diagnostic_wire) return;
        const needed = try std.math.add(usize, 24, wire.len);
        if (needed > self.diagnostic_trace.len - self.diagnostic_trace_len) return error.DiagnosticTraceCapacity;
        const record = self.diagnostic_trace[self.diagnostic_trace_len..][0..needed];
        @memset(record[0..24], 0);
        put(u16, record, 0, 1);
        record[2] = record_type;
        record[3] = @intFromEnum(self.stage);
        put(u32, record, 4, self.diagnostic_iteration);
        put(u64, record, 8, ordinal);
        put(u32, record, 16, @intCast(wire.len));
        @memcpy(record[24..], wire);
        self.diagnostic_trace_len += needed;
        self.diagnostic_trace_records += 1;
    }
    // Allocation envelope v1: u16 version, u8 stage, u8 zero, u32 local
    // iteration, u64 Control call delta, u64 Render call delta; no new timer.
    fn retainAllocations(self: *Probe, control_delta: u64, render_delta: u64) !void {
        if (!self.opt.retain_diagnostic_wire) return;
        if (24 > self.diagnostic_allocations.len - self.diagnostic_allocation_len) return error.DiagnosticAllocationCapacity;
        const record = self.diagnostic_allocations[self.diagnostic_allocation_len..][0..24];
        @memset(record, 0);
        put(u16, record, 0, 1);
        record[2] = @intFromEnum(self.stage);
        put(u32, record, 4, self.diagnostic_iteration);
        put(u64, record, 8, control_delta);
        put(u64, record, 16, render_delta);
        self.diagnostic_allocation_len += 24;
    }
    fn collectTrace(self: *Probe) !void {
        @setEvalBranchQuota(100_000);
        const status = try self.owner.?.snapshotV1();
        self.status_seen = true;
        self.status_inputs_dropped = status.trace_inputs_dropped;
        self.status_schedule_dropped = status.trace_schedule_dropped;
        self.status_observations_dropped = status.dropped_observations;
        self.status_counter_exhausted = status.trace_counter_exhausted;
        if (status.trace_inputs_dropped != 0 or status.trace_schedule_dropped != 0 or
            status.dropped_observations != 0 or status.trace_counter_exhausted) return error.DiagnosticLoss;
        const copied = try self.owner.?.copyAndDrainTraceWithProvenanceV1(self.trace_inputs, self.trace_schedule);
        const batch = copied.batch;
        if (batch.input_begin != self.trace_input_next or batch.schedule_begin != self.trace_schedule_next or
            batch.inputs_dropped != 0 or batch.schedule_dropped != 0 or batch.counter_exhausted) return error.TraceContinuity;
        self.trace_contract = @tagName(copied.requirements.replay_contract);
        self.trace_live_capture = @tagName(copied.requirements.live_capture);
        var wire: [music.trace.schema.max_record_bytes]u8 = undefined;
        for (self.trace_inputs[0..batch.input_count], 0..) |entry, i| {
            var encoder: music.trace.codec.Encoder = .{ .bytes = &wire };
            try encoder.put(entry);
            try self.retainTrace(1, try std.math.add(u64, batch.input_begin, @intCast(i)), wire[0..encoder.offset]);
            self.trace_hash.update("input");
            self.trace_hash.update(wire[0..encoder.offset]);
        }
        for (self.trace_schedule[0..batch.schedule_count], 0..) |entry, i| {
            var encoder: music.trace.codec.Encoder = .{ .bytes = &wire };
            try encoder.put(entry);
            try self.retainTrace(2, try std.math.add(u64, batch.schedule_begin, @intCast(i)), wire[0..encoder.offset]);
            self.trace_hash.update("schedule");
            self.trace_hash.update(wire[0..encoder.offset]);
        }
        self.trace_input_next = try std.math.add(u64, self.trace_input_next, batch.input_count);
        self.trace_schedule_next = try std.math.add(u64, self.trace_schedule_next, batch.schedule_count);
    }
    fn tick(self: *Probe) !void {
        _ = try self.control.?.controlTickV1(audio.runtime.max_control_drain);
        self.control_calls += 1;
    }
    fn render(self: *Probe) !void {
        try self.negotiated.render(self.adapter(), self.scratch, self.pcm, quantum);
        self.render_calls += 1;
    }
    fn observe(self: *Probe) !void {
        for (self.pcm) |sample| if (!std.math.isFinite(sample)) return error.NonfinitePcm;
        self.semantic.update("pcm256-stereo-le");
        self.semantic.update(std.mem.asBytes(self.pcm));
        try self.collectReceipts();
        try self.collectProfile();
        try self.collectTrace();
        const accounting = self.adapter().accounting();
        if (accounting.pending_frames != 0 or accounting.flushed_frames != 0 or accounting.device_epoch != 1 or
            accounting.generated_frames != accounting.submitted_frames or accounting.delivery != .unavailable) return error.AccountingMismatch;
        var bytes: [64]u8 = @splat(0);
        put(u64, &bytes, 0, accounting.generated_frames);
        put(u64, &bytes, 8, accounting.submitted_frames);
        put(u64, &bytes, 16, accounting.device_epoch);
        put(u64, &bytes, 24, accounting.epoch_submitted_frames);
        put(u64, &bytes, 32, accounting.pending_start_frame);
        put(u64, &bytes, 40, accounting.pending_end_frame);
        self.semantic.update("accounting-v1");
        self.semantic.update(&bytes);
    }
    fn execute(self: *Probe) !void {
        const bank_bytes = try std.Io.Dir.cwd().readFileAlloc(self.io, self.opt.bank, self.allocator, .limited(32 * 1024 * 1024));
        defer self.allocator.free(bank_bytes);
        const actual_bank_hash = digest(bank_bytes);
        if (!std.mem.eql(u8, &actual_bank_hash, &self.bank_hash)) return error.BankIdentityMismatch;
        self.control = try audio.ControlRuntime.create(self.allocator);
        self.renderer = try self.allocator.create(audio.RuntimeRenderer);
        self.renderer.?.initInPlace(self.control.?, 48000);
        self.owner = try music.MusicRuntime.createV1(self.allocator, self.control.?, self.renderer.?, .{ .context = 1, .seed = 1, .quantum_frames = quantum, .control_driver = .integrated });
        if (self.opt.gated()) {
            self.backend = try self.allocator.create(device.RuntimeOfflineBackend);
            try self.backend.?.initInPlace(self.renderer.?, quantum, 2);
        } else {
            self.standalone = try self.allocator.create(device.RuntimeFixedQuantumAdapter);
            try self.standalone.?.initInPlace(self.renderer.?, quantum, 2);
        }
        if (self.opt.enabled()) try self.owner.?.configureProfilingStartupV1(.{ .enabled = true, .run_id = self.opt.run_id });
        const loading = try self.owner.?.loadBank(bank_bytes);
        if (try self.owner.?.pollLoad(loading) != .pending) return error.UnexpectedLoad;
        if (!try self.owner.?.workerOneV1()) return error.LoadDidNotWork;
        const loaded = try self.owner.?.pollLoad(loading);
        if (loaded != .ready) return error.LoadNotReady;
        self.bank = loaded.ready.bank;
        try self.owner.?.acknowledgeLoad(loading);
        try self.request(try self.owner.?.start(self.bank.?, source.state_calm), source.state_calm);
        try self.tick();
        try self.render();
        try self.observe();
        try self.tick();
        try self.collectReceipts();
        try self.collectProfile();
        try self.collectTrace();
        if (!self.accepted or !self.executed) return error.StartIncomplete;
        const clock = try music.trace.metrics.Clock.init();
        for (0..calibration_count) |i| {
            if (self.opt.controlled_timing) {
                const before = try clock.now();
                const cpu_before = if (self.opt.cpuObserver()) try threadCpuNow() else 0;
                const cpu_after = if (self.opt.cpuObserver()) try threadCpuNow() else 0;
                self.durations[i] = try elapsed(clock, before);
                if (self.opt.cpuObserver()) {
                    self.cpu_durations[i] = try cpuDelta(cpu_before, cpu_after);
                    self.cpu_calibration_written += 1;
                }
            } else {
                const before = try clock.now();
                self.durations[i] = try elapsed(clock, before);
            }
            self.calibration_written += 1;
        }
        const total = self.opt.warmup() + self.opt.measured();
        for (0..total) |i| {
            self.stage = if (i < self.opt.warmup()) .warmup else .measured;
            self.diagnostic_iteration = @intCast(if (i < self.opt.warmup()) i else i - self.opt.warmup());
            if (i == self.opt.warmup()) {
                self.first_measured_render_ordinal = self.render_calls;
                self.measured_start_live_bytes = self.tracked.live;
                self.tracked.measured_peak = self.tracked.live;
                self.tracked.measuring = true;
            }
            if (i % 128 == 0) {
                if (!self.accepted or !self.executed) return error.PreviousRequestIncomplete;
                const target = if ((i / 128) % 2 == 0) source.state_active else source.state_calm;
                try self.request(try self.owner.?.submitV1(self.bank.?, .{ .set_state = .{ .state = target } }), target);
            }
            const allocations_before_control = self.tracked.calls;
            const control_timing: [2]u64 = if (self.opt.controlled_timing) timing: {
                const before = try clock.now();
                const cpu_before = if (self.opt.cpuObserver()) try threadCpuNow() else 0;
                _ = try self.control.?.controlTickV1(audio.runtime.max_control_drain);
                const cpu_after = if (self.opt.cpuObserver()) try threadCpuNow() else 0;
                const wall_ns = try elapsed(clock, before);
                // Delta validation and storage occur after wall_end.
                break :timing .{ wall_ns, if (self.opt.cpuObserver()) try cpuDelta(cpu_before, cpu_after) else 0 };
            } else timing: {
                // Preserve the original mode's bracket without CPU branches.
                const before = try clock.now();
                _ = try self.control.?.controlTickV1(audio.runtime.max_control_drain);
                break :timing .{ try elapsed(clock, before), 0 };
            };
            const control_ns = control_timing[0];
            const control_cpu_ns = control_timing[1];
            self.control_calls += 1;
            // Control may legitimately allocate; record each observed delta,
            // not a new invented Control zero-allocation contract.
            const control_allocations = self.tracked.calls - allocations_before_control;
            if (i >= self.opt.warmup()) {
                self.control_allocator_calls += control_allocations;
                self.control_allocator_calls_max = @max(self.control_allocator_calls_max, control_allocations);
                if (control_allocations != 0) self.control_quanta_with_allocator_calls += 1;
            }
            const allocations_before_render = self.tracked.calls;
            segmented.beginRender(@intFromEnum(self.stage), self.render_calls);
            const render_timing: [2]u64 = if (self.opt.controlled_timing) timing: {
                const before = try clock.now();
                const cpu_before = if (self.opt.cpuObserver()) try threadCpuNow() else 0;
                try self.negotiated.render(self.adapter(), self.scratch, self.pcm, quantum);
                const cpu_after = if (self.opt.cpuObserver()) try threadCpuNow() else 0;
                const wall_ns = try elapsed(clock, before);
                segmented.endRender();
                // Delta validation and storage occur after wall_end.
                break :timing .{ wall_ns, if (self.opt.cpuObserver()) try cpuDelta(cpu_before, cpu_after) else 0 };
            } else timing: {
                // Preserve the original mode's bracket without CPU branches.
                const before = try clock.now();
                try self.negotiated.render(self.adapter(), self.scratch, self.pcm, quantum);
                break :timing .{ try elapsed(clock, before), 0 };
            };
            try segmented.check();
            const render_ns = render_timing[0];
            const render_cpu_ns = render_timing[1];
            self.render_calls += 1;
            const render_allocations = self.tracked.calls - allocations_before_render;
            if (i >= self.opt.warmup()) self.render_allocator_calls += render_allocations;
            try self.retainAllocations(control_allocations, render_allocations);
            if (render_allocations != 0) return error.TimedRenderAllocation;
            if (i >= self.opt.warmup()) {
                const at = i - self.opt.warmup();
                self.durations[calibration_count + at] = control_ns;
                self.durations[calibration_count + self.opt.measured() + at] = render_ns;
                if (self.opt.cpuObserver()) {
                    self.cpu_durations[calibration_count + at] = control_cpu_ns;
                    self.cpu_durations[calibration_count + self.opt.measured() + at] = render_cpu_ns;
                    self.cpu_control_written += 1;
                    self.cpu_render_written += 1;
                }
                self.measured_written += 1;
            }
            try self.observe();
        }
        try segmented.requireComplete();
        self.measured_end_live_bytes = self.tracked.live;
        self.tracked.measuring = false;
        if (!self.accepted or !self.executed) return error.FinalRequestIncomplete;
        self.stage = .cleanup;
        self.diagnostic_iteration = std.math.maxInt(u32);
        try self.owner.?.shutdown();
        for (0..10) |_| {
            try self.tick();
            try self.collectReceipts();
            try self.collectProfile();
            try self.collectTrace();
        }
        for (0..2) |_| {
            try self.render();
            try self.observe();
        }
        for (0..2) |_| {
            try self.tick();
            try self.collectReceipts();
            try self.collectProfile();
            try self.collectTrace();
        }
        if (self.executed_state_checks != self.requests) return error.IncompleteStateOracle;
        if (self.opt.enabled()) {
            if (self.operation_counts[@intFromEnum(profiling.Operation.planner_start)] == 0 or
                self.operation_counts[@intFromEnum(profiling.Operation.planner_transition)] == 0 or
                self.operation_counts[@intFromEnum(profiling.Operation.planner_pcm)] == 0) return error.MissingPlannerOperation;
        } else {
            for (self.operation_counts) |count| if (count != 0) return error.UnexpectedProfiling;
        }
        const final_profile = self.last_profile.?;
        if (self.opt.enabled()) {
            try final_profile.render.requireValid();
            try final_profile.control.requireValid();
            try final_profile.planner.requireValid();
        }
        const result = try self.owner.?.destroyQuiescent();
        self.owner = null;
        self.cleanup_leases = result.sample_leases;
        self.cleanup_instances = result.live_instances;
        if (result.sample_leases != 0 or result.live_instances != 0) return error.IncompleteCleanup;
        self.cleanup_verified = true;
        self.allocator.destroy(self.renderer.?);
        self.renderer = null;
        self.allocator.destroy(self.control.?);
        self.control = null;
        if (self.backend) |b| self.allocator.destroy(b);
        if (self.standalone) |b| self.allocator.destroy(b);
        self.backend = null;
        self.standalone = null;
        if (self.tracked.budget_exhausted) return error.DiagnosticAllocationBudget;
    }
};

const FileFact = struct { path: []const u8, bytes: usize, sha256: []const u8 };
const ReadingFact = struct {
    status: []const u8,
    samples: u64,
    lost: u64,
    pending: u64,
    total_nanos: u64 = 0,
    max_nanos: u64 = 0,
    clock_resolution_ns: ?u64 = null,
};
fn readingFact(value: ?profiling.Reading) ReadingFact {
    const r = value orelse return .{ .status = "not_observed", .samples = 0, .lost = 0, .pending = 0 };
    return .{ .status = @tagName(r.status), .samples = r.samples, .lost = r.lost, .pending = r.pending, .total_nanos = r.total_nanos, .max_nanos = r.max_nanos };
}
fn typeFact(comptime T: type) struct { size: usize, alignment: usize } {
    return .{ .size = @sizeOf(T), .alignment = @alignOf(T) };
}
fn writeExclusive(a: std.mem.Allocator, io: std.Io, root: []const u8, name: []const u8, bytes: []const u8) !void {
    const path = try std.fs.path.join(a, &.{ root, name });
    defer a.free(path);
    const file = try std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true });
    defer file.close(io);
    var writer = file.writerStreaming(io, &.{});
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
}
fn artifacts(self: *Probe, failure: ?[]const u8) !void {
    const external = std.mem.sliceAsBytes(self.durations);
    const internal = self.internal[0..self.internal_len];
    const receipts = self.receipts[0..self.receipt_len];
    try writeExclusive(self.allocator, self.io, self.opt.out, "external.bin", external);
    try writeExclusive(self.allocator, self.io, self.opt.out, "internal.bin", internal);
    try writeExclusive(self.allocator, self.io, self.opt.out, "receipts.bin", receipts);
    const ext_hex = std.fmt.bytesToHex(digest(external), .lower);
    const int_hex = std.fmt.bytesToHex(digest(internal), .lower);
    const rcpt_hex = std.fmt.bytesToHex(digest(receipts), .lower);
    const bank_hex = std.fmt.bytesToHex(self.bank_hash, .lower);
    var semantic_hash: [32]u8 = undefined;
    self.semantic.final(&semantic_hash);
    const semantic_hex = std.fmt.bytesToHex(semantic_hash, .lower);
    var trace_digest: [32]u8 = undefined;
    self.trace_hash.final(&trace_digest);
    const trace_hex = std.fmt.bytesToHex(trace_digest, .lower);
    const files = [_]FileFact{
        .{ .path = "external.bin", .bytes = external.len, .sha256 = &ext_hex },
        .{ .path = "internal.bin", .bytes = internal.len, .sha256 = &int_hex },
        .{ .path = "receipts.bin", .bytes = receipts.len, .sha256 = &rcpt_hex },
    };
    if (self.opt.retain_diagnostic_wire) {
        const raw_trace = self.diagnostic_trace[0..self.diagnostic_trace_len];
        const raw_allocations = self.diagnostic_allocations[0..self.diagnostic_allocation_len];
        try writeExclusive(self.allocator, self.io, self.opt.out, "trace-wire.bin", raw_trace);
        try writeExclusive(self.allocator, self.io, self.opt.out, "allocator-wire.bin", raw_allocations);
        const raw_trace_hex = std.fmt.bytesToHex(digest(raw_trace), .lower);
        const raw_allocations_hex = std.fmt.bytesToHex(digest(raw_allocations), .lower);
        const extra_files = [_]FileFact{
            .{ .path = "trace-wire.bin", .bytes = raw_trace.len, .sha256 = &raw_trace_hex },
            .{ .path = "allocator-wire.bin", .bytes = raw_allocations.len, .sha256 = &raw_allocations_hex },
        };
        var diagnostic_storage: [4096]u8 = undefined;
        var diagnostic_writer = std.Io.Writer.fixed(&diagnostic_storage);
        try std.json.Stringify.value(.{
            .schema_version = @as(u32, 1),
            .status = if (failure == null) "complete" else "invalid",
            .trace_records = self.diagnostic_trace_records,
            .trace_sha256 = trace_hex[0..],
            .allocation_records = self.diagnostic_allocation_len / 24,
            .trace_capacity_bytes = self.diagnostic_trace.len,
            .allocation_capacity_bytes = self.diagnostic_allocations.len,
            .allocation_budget_bytes = self.tracked.limit,
            .allocator_budget_exhausted = self.tracked.budget_exhausted,
            .stage_iteration_semantics = "trace drain observation, not payload occurrence or retirement time",
            .trace_wire = "24-byte LE header: u16 version=1,u8 type(1=input,2=schedule),u8 stage,u32 local_iteration,u64 per_type_ordinal,u32 payload_bytes,u32 zero; canonical codec payload follows",
            .allocation_wire = "24-byte LE record: u16 version=1,u8 stage,u8 zero,u32 local_iteration,u64 control_calls_delta,u64 render_calls_delta",
            .stage_order = [_][]const u8{ "setup", "warmup", "measured", "cleanup" },
            .non_workload_iteration = std.math.maxInt(u32),
            .files = extra_files,
        }, .{}, &diagnostic_writer);
        try diagnostic_writer.writeByte('\n');
        try writeExclusive(self.allocator, self.io, self.opt.out, "diagnostic-wire.json", diagnostic_writer.buffered());
    }
    if (self.opt.controlled_timing) {
        const cpu_bytes: []const u8 = if (self.opt.cpuObserver()) std.mem.sliceAsBytes(self.cpu_durations) else &.{};
        try writeExclusive(self.allocator, self.io, self.opt.out, "thread-cpu.bin", cpu_bytes);
        const cpu_hex = std.fmt.bytesToHex(digest(cpu_bytes), .lower);
        const cpu_files = [_]FileFact{.{ .path = "thread-cpu.bin", .bytes = cpu_bytes.len, .sha256 = &cpu_hex }};
        var cpu_storage: [4096]u8 = undefined;
        var cpu_writer = std.Io.Writer.fixed(&cpu_storage);
        try std.json.Stringify.value(.{
            .schema_version = @as(u32, 1),
            .status = if (failure != null) "invalid" else if (self.opt.cpuObserver()) "observed" else "not_observed",
            .mode = "standalone_profiler_segmented_observer_v1",
            .condition = @tagName(self.opt.condition),
            .run_id = self.opt.run_id,
            .bank_sha256 = bank_hex[0..],
            .adapter = "standalone",
            .profiling_enabled = self.opt.enabled(),
            .cpu_observer = self.opt.cpuObserver(),
            .clock_source = "linux_CLOCK_THREAD_CPUTIME_ID",
            .units = "ns",
            .clock_resolution = "not_measured",
            .warmup = "128 iterations in every cell use the same actual CPU reads; warmup CPU values are validated but not retained",
            .measured_index = "4096 stage-local measured iterations 0..4095 separately for Control and Render",
            .observer_cost = "wall bracket includes CPU syscalls plus observer timestamp validation and conversion; not bare syscall cost",
            .cpu_capacity_bytes = self.cpu_durations.len * @sizeOf(u64),
            .cpu_touch_stride_bytes = @as(usize, 512 * @sizeOf(u64)),
            .cpu_touch_stores = (self.cpu_durations.len + 511) / 512 + @intFromBool(self.cpu_durations.len != 0),
            .cpu_touch_method = "volatile u64 at every 4096-byte buffer offset and final u64, outside timing; not a native RSS claim",
            .cpu_calibration_written = self.cpu_calibration_written,
            .cpu_control_written = self.cpu_control_written,
            .cpu_render_written = self.cpu_render_written,
            .order = [_][]const u8{ "calibration", "control", "render" },
            .cell_meanings = .{ .A = "profiling_off_markers_off", .B = "profiling_on_markers_off", .C = "profiling_off_markers_on", .D = "profiling_on_markers_on" },
            .bracket = "wall_start, thread_cpu_start, public_call, thread_cpu_end, wall_end",
            .calibration = "8192 identical brackets without public_call or inner profiling; retained raw, never subtracted",
            .wire = "u64 LE: 8192 calibration, 4096 measured Control, 4096 measured Render; CPU observation is enabled in all four cells",
            .internal_alignment = "join complete scope/sequence/stage to the same call ordinal; array index alone is not proof",
            .wall_minus_cpu = "not computed here; signed offline difference may be negative, never clamp",
            .files = cpu_files,
        }, .{}, &cpu_writer);
        try cpu_writer.writeByte('\n');
        try writeExclusive(self.allocator, self.io, self.opt.out, "controlled-timing.json", cpu_writer.buffered());
    }
    const segmented_bytes = segmented.bytes();
    try writeExclusive(self.allocator, self.io, self.opt.out, "segmented-wire.bin", segmented_bytes);
    const segmented_hex = std.fmt.bytesToHex(digest(segmented_bytes), .lower);
    const segmented_files = [_]FileFact{.{ .path = "segmented-wire.bin", .bytes = segmented_bytes.len, .sha256 = &segmented_hex }};
    var segmented_json_storage: [4096]u8 = undefined;
    var segmented_writer = std.Io.Writer.fixed(&segmented_json_storage);
    try std.json.Stringify.value(.{
        .schema_version = @as(u32, 1),
        .status = if (failure != null) "invalid" else if (segmented.enabled) "observed" else "not_observed",
        .mode = "standalone_profiler_segmented_observer_v1",
        .condition = @tagName(self.opt.condition),
        .run_id = self.opt.run_id,
        .bank_sha256 = bank_hex[0..],
        .adapter = "standalone",
        .profiling_enabled = self.opt.enabled(),
        .markers_enabled = segmented.enabled,
        .cpu_observer = true,
        .buffer_capacity_bytes = self.segmented_storage.len,
        .touch_stride_bytes = @as(usize, 4096),
        .touch_stores = self.segmented_storage.len / 4096 + 1,
        .header_bytes = segmented.header_bytes,
        .record_bytes = segmented.record_bytes,
        .records = segmented.recordCount(),
        .expected_measured = segmented.measured_records,
        .first_measured_render_ordinal = self.first_measured_render_ordinal,
        .ordinal_semantics = "zero-based actual Render call ordinal including setup/warmup; matches internal render scope sequence, not a stage-local index",
        .warmup = "128 same marker clock paths, discarded; setup/cleanup markers inactive",
        .slot_names = [_][]const u8{ "outer_start_envelope", "original_profile_end_observed", "profile_publication_done", "accounting_before", "accounting_after", "conversion_loop_done", "outer_return_envelope" },
        .valid_mask = if (segmented.enabled) (if (self.opt.enabled()) @as(u32, 127) else @as(u32, 121)) else 0,
        .clock_wall = "linux_CLOCK_MONOTONIC_same_domain_as_metrics_Clock",
        .clock_cpu = "linux_CLOCK_THREAD_CPUTIME_ID",
        .units = "ns",
        .clock_precision = "not_measured",
        .boundary_semantics = "slot0 before outer wall_start, slot6 after outer wall_end; boundary marker costs excluded from outer duration, interior costs included; envelope is not an exact outer absolute anchor",
        .original_end_semantics = "forwarded unchanged from original render profiling end clock; absent zero with slots1/2 absent when profiling off",
        .observer_failure = segmented.failureName(),
        .files = segmented_files,
    }, .{}, &segmented_writer);
    try segmented_writer.writeByte('\n');
    try writeExclusive(self.allocator, self.io, self.opt.out, "segmented-timing.json", segmented_writer.buffered());
    const storage = try self.allocator.alloc(u8, 256 * 1024);
    defer self.allocator.free(storage);
    var writer = std.Io.Writer.fixed(storage);
    const profile = self.last_profile;
    const selected: usize = @sizeOf(audio.ControlRuntime) + @sizeOf(audio.RuntimeRenderer) + @sizeOf(music.MusicRuntime) +
        (if (self.opt.gated()) @as(usize, @sizeOf(device.RuntimeOfflineBackend)) else @as(usize, @sizeOf(device.RuntimeFixedQuantumAdapter)));
    try std.json.Stringify.value(.{
        .schema_version = @as(u32, 1),
        .status = if (failure == null) "complete" else "invalid",
        .compiled_mode = @tagName(builtin.mode),
        .target_arch = @tagName(builtin.cpu.arch),
        .condition = @tagName(self.opt.condition),
        .phase = @tagName(self.opt.phase),
        .run_id = self.opt.run_id,
        .warmup_iterations = self.opt.warmup(),
        .measured_iterations = self.opt.measured(),
        .clock_samples = calibration_count,
        .calibration_written = self.calibration_written,
        .measured_written = self.measured_written,
        .bank_sha256 = bank_hex[0..],
        .semantic_sha256 = semantic_hex[0..],
        .failure = failure,
        .requests = self.requests,
        .committed_state_checks = self.executed_state_checks,
        .receipt_records = self.receipt_len / 128,
        .render_calls_including_setup_cleanup = self.render_calls,
        .control_calls_including_setup_cleanup = self.control_calls,
        .allocation_measurement = .{ .control_allocator_calls = self.control_allocator_calls, .control_allocator_calls_max = self.control_allocator_calls_max, .control_quanta_with_allocator_calls = self.control_quanta_with_allocator_calls, .render_allocator_calls = self.render_allocator_calls, .measured_start_live_bytes = self.measured_start_live_bytes, .measured_end_live_bytes = self.measured_end_live_bytes, .measured_max_live_bytes = self.tracked.measured_peak, .calls_include_alloc_resize_remap_free = true, .control_zero_allocation_required = false, .coverage = "only_requests_via_supplied_tracked_allocator_not_C_OS_or_other_allocators" },
        .cleanup = .{ .verified = self.cleanup_verified, .sample_leases = self.cleanup_leases, .live_instances = self.cleanup_instances },
        .profiling = .{ .enabled = self.opt.enabled(), .render = readingFact(if (profile) |p| p.render else null), .control = readingFact(if (profile) |p| p.control else null), .planner = readingFact(if (profile) |p| p.planner else null), .retained_samples = self.retained, .retained_total_nanos = self.scope_sums, .retained_max_nanos = self.scope_max, .operation_counts = self.operation_counts, .operation_order = [_][]const u8{ "render", "shutdown_render", "integrated_tick", "live_tick", "chronology_tick", "planner_start", "planner_transition", "planner_pcm" } },
        .footprint = .{ .control = typeFact(audio.ControlRuntime), .renderer = typeFact(audio.RuntimeRenderer), .music_runtime = typeFact(music.MusicRuntime), .adapter = typeFact(device.RuntimeFixedQuantumAdapter), .backend = typeFact(device.RuntimeOfflineBackend), .timing_owner = typeFact(profiling.Owner), .selected_object_bytes = selected, .duration_buffer_bytes = self.durations.len * @sizeOf(u64), .thread_cpu_buffer_bytes = self.cpu_durations.len * @sizeOf(u64), .segmented_buffer_bytes = self.segmented_storage.len, .internal_capacity_bytes = internal_cap, .receipt_capacity_bytes = receipt_cap, .pcm_buffer_bytes = @sizeOf(@TypeOf(self.pcm.*)), .scratch_buffer_bytes = @sizeOf(@TypeOf(self.scratch.*)), .drain_scratch_bytes = self.drain_scratch.len * @sizeOf(profiling.Sample), .retained_trace_capacity_bytes = self.diagnostic_trace.len, .allocation_delta_capacity_bytes = self.diagnostic_allocations.len, .allocation_budget_bytes = self.tracked.limit, .trace_copy_buffer_bytes = self.trace_inputs.len * @sizeOf(music.trace.Input) + self.trace_schedule.len * @sizeOf(music.trace.ScheduleEntry), .internal_sample_size = @sizeOf(profiling.Sample), .profiling_storage_bytes = 3 * @sizeOf(profiling.Owner) + @sizeOf(u8), .peak_allocator_bytes = self.tracked.peak, .allocator_calls = self.tracked.calls, .stack_usage = "not_measured", .native_default_branch_cost = "not_measured" },
        .trace = .{ .observed = self.status_seen, .inputs = self.trace_input_next, .schedule = self.trace_schedule_next, .inputs_dropped = self.status_inputs_dropped, .schedule_dropped = self.status_schedule_dropped, .observations_dropped = self.status_observations_dropped, .counter_exhausted = self.status_counter_exhausted, .replay_contract = self.trace_contract, .live_capture = self.trace_live_capture, .sha256 = trace_hex[0..], .fresh_replay = "not_performed" },
        .files = files,
    }, .{}, &writer);
    try writer.writeByte('\n');
    try writeExclusive(self.allocator, self.io, self.opt.out, "report.json", writer.buffered());
}
fn hashArgument(value: []const u8) ![32]u8 {
    if (value.len != 64) return error.InvalidHash;
    var hash: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&hash, value) catch return error.InvalidHash;
    return hash;
}
fn options(args: []const []const u8) !Options {
    if (args.len != 14 and args.len != 16 and args.len != 18) return error.ArgumentCount;
    var cond: ?Condition = null;
    var phase: ?Phase = null;
    var run_id: ?u64 = null;
    var bank: ?[]const u8 = null;
    var hash: ?[32]u8 = null;
    var out: ?[]const u8 = null;
    var retain: ?bool = null;
    var controlled: ?bool = null;
    var segmented_mode: ?bool = null;
    var i: usize = 0;
    while (i < args.len) : (i += 2) {
        const key = args[i];
        const value = args[i + 1];
        if (std.mem.eql(u8, key, "--condition")) {
            if (cond != null) return error.DuplicateArgument;
            cond = std.meta.stringToEnum(Condition, value) orelse return error.InvalidCondition;
        } else if (std.mem.eql(u8, key, "--phase")) {
            if (phase != null) return error.DuplicateArgument;
            phase = std.meta.stringToEnum(Phase, value) orelse return error.InvalidPhase;
        } else if (std.mem.eql(u8, key, "--run-id")) {
            if (run_id != null) return error.DuplicateArgument;
            run_id = try std.fmt.parseInt(u64, value, 10);
        } else if (std.mem.eql(u8, key, "--bank")) {
            if (bank != null) return error.DuplicateArgument;
            bank = value;
        } else if (std.mem.eql(u8, key, "--bank-sha256")) {
            if (hash != null) return error.DuplicateArgument;
            hash = try hashArgument(value);
        } else if (std.mem.eql(u8, key, "--out")) {
            if (out != null) return error.DuplicateArgument;
            out = value;
        } else if (std.mem.eql(u8, key, "--retain-diagnostic-wire")) {
            if (retain != null) return error.DuplicateArgument;
            if (!std.mem.eql(u8, value, "v1")) return error.InvalidDiagnosticWire;
            retain = true;
        } else if (std.mem.eql(u8, key, "--controlled-timing")) {
            if (controlled != null) return error.DuplicateArgument;
            if (!std.mem.eql(u8, value, "v1")) return error.InvalidControlledTiming;
            controlled = true;
        } else if (std.mem.eql(u8, key, "--segmented-timing")) {
            if (segmented_mode != null) return error.DuplicateArgument;
            if (!std.mem.eql(u8, value, "v1")) return error.InvalidSegmentedTiming;
            segmented_mode = true;
        } else return error.UnknownArgument;
    }
    if (segmented_mode != true) return error.MissingSegmentedTiming;
    const result: Options = .{ .condition = cond orelse return error.MissingArgument, .phase = phase orelse return error.MissingArgument, .run_id = run_id orelse return error.MissingArgument, .bank = bank orelse return error.MissingArgument, .bank_hash = hash orelse return error.MissingArgument, .out = out orelse return error.MissingArgument, .retain_diagnostic_wire = true, .controlled_timing = true };
    if (segmented.enabled != (result.condition == .C or result.condition == .D)) return error.SegmentedBinaryConditionMismatch;
    if (result.retain_diagnostic_wire and result.phase != .qualification) return error.DiagnosticWireQualificationOnly;
    if (result.run_id == 0 or !std.fs.path.isAbsolute(result.bank) or !std.fs.path.isAbsolute(result.out)) return error.InvalidArgument;
    return result;
}
fn command(init: std.process.Init) !void {
    if (builtin.os.tag != .linux or builtin.cpu.arch.endian() != .little) return error.UnsupportedDiagnosticPlatform;
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer args.deinit();
    _ = args.skip();
    var slots: [18][]const u8 = undefined;
    var count: usize = 0;
    while (args.next()) |arg| {
        if (count == slots.len) return error.ArgumentCount;
        slots[count] = arg;
        count += 1;
    }
    if (count == 2 and std.mem.eql(u8, slots[0], "--prepare-bank")) {
        if (!std.fs.path.isAbsolute(slots[1])) return error.InvalidArgument;
        const bytes = try source.build(init.gpa);
        defer init.gpa.free(bytes);
        const file = try std.Io.Dir.cwd().createFile(init.io, slots[1], .{ .exclusive = true });
        defer file.close(init.io);
        var writer = file.writerStreaming(init.io, &.{});
        try writer.interface.writeAll(bytes);
        try writer.interface.flush();
        return;
    }
    const opt = try options(slots[0..count]);
    // Directory creation is exclusive: cannot overwrite a preceding cell.
    try std.Io.Dir.cwd().createDir(init.io, opt.out, .default_dir);
    var tracked: Tracked = .{ .child = init.gpa, .limit = if (opt.retain_diagnostic_wire) diagnostic_budget else null };
    const probe = try Probe.create(tracked.allocator(), &tracked, init.io, opt);
    probe.execute() catch |err| {
        // A failed runtime/cleanup keeps all still-owned storage until this
        // dedicated process exits. No false destroy/zero-lease claim is made.
        artifacts(probe, @errorName(err)) catch {};
        return err;
    };
    try artifacts(probe, null);
    probe.destroyStorage();
    if (opt.retain_diagnostic_wire) {
        if (tracked.budget_exhausted) return error.DiagnosticAllocationBudget;
        if (tracked.live != 0) return error.DiagnosticAllocatorLeak;
    }
}
pub fn main(init: std.process.Init) void {
    command(init) catch |err| {
        var stderr = std.Io.File.stderr().writerStreaming(init.io, &.{});
        stderr.interface.print("segmented-cost-probe-v1 failed: {s}; inspect retained artifacts; cleanup not inferred\n", .{@errorName(err)}) catch {};
        stderr.interface.flush() catch {};
        std.process.exit(1);
    };
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &.{});
    stdout.interface.writeAll("segmented-cost-probe-v1 ok\n") catch std.process.exit(1);
    stdout.interface.flush() catch std.process.exit(1);
}

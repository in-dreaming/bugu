//! Embedded default-off profiling. No external lifetime pointer or live reset.
//! Producer exclusion belongs to the actual runtime guards; one Control-thread
//! consumer copies each SPSC ring. Clock failure/loss never changes audio results.
const std = @import("std");
const builtin = @import("builtin");
const metrics = @import("sme-trace").metrics;
pub const capacity: usize = 1024;
pub const Scope = enum(u8) { render, control, planner };
pub const Operation = enum(u8) { render, shutdown_render, integrated_tick, live_tick, chronology_tick, planner_start, planner_transition, planner_pcm };
pub const Status = enum(u8) { disabled, unsupported, invalid, valid };
pub const Config = struct {
    enabled: bool = false,
    run_id: u64 = 0,
    pub fn validate(self: Config) !void {
        if (self.enabled and self.run_id == 0) return error.InvalidArgument;
    }
};
pub const Sample = struct {
    run_id: u64,
    sequence: u64,
    nanos: u64,
    scope: Scope,
    operation: Operation,
    /// Requested Render frames only (zero for Control/Planner), NOT completed
    /// output accounting. Samples include guarded attempts that return errors.
    /// No callback/device deadline is inferred.
    frame_count: u32,
};
pub const Reading = struct {
    run_id: u64,
    status: Status,
    samples: u64,
    total_nanos: u64,
    max_nanos: u64,
    lost: u64,
    pending: u64,
    /// The conversion unit/frequency is not a resolution or accuracy guarantee.
    clock_resolution_ns: ?u64 = null,
    pub fn requireValid(self: Reading) !void {
        if (self.status == .disabled or self.status == .unsupported) return error.UnsupportedProducer;
        if (self.status != .valid or self.samples == 0 or self.lost != 0) return error.InvalidMeasurement;
    }
};
pub const Start = struct { nanos: u64, operation: Operation, frames: u32 };
const TestClock = struct { next: u64 = 100, step: u64 = 10, fail: bool = false };
pub const Owner = struct {
    // Immutable after genuine host startup. No active reconfiguration/reset API.
    configured: bool = false,
    enabled: bool = false,
    run_id: u64 = 0,
    scope: Scope = .render,
    clock: ?metrics.Clock = null,
    storage: [capacity]Sample = undefined,
    head: std.atomic.Value(u64) = .init(0),
    tail: std.atomic.Value(u64) = .init(0),
    samples: std.atomic.Value(u64) = .init(0),
    total: std.atomic.Value(u64) = .init(0),
    maximum: std.atomic.Value(u64) = .init(0),
    lost: std.atomic.Value(u64) = .init(0),
    invalid: std.atomic.Value(bool) = .init(false),
    test_clock: if (builtin.is_test) ?TestClock else void = if (builtin.is_test) null else {},
    /// MusicRuntime is memset-initialized; restore metadata defaults explicitly.
    /// Storage remains unread until its producer publishes that exact slot.
    pub fn initDisabledInPlace(self: *Owner) void {
        self.configured = false;
        self.enabled = false;
        self.run_id = 0;
        self.scope = .render;
        self.clock = null;
        self.head = .init(0);
        self.tail = .init(0);
        self.samples = .init(0);
        self.total = .init(0);
        self.maximum = .init(0);
        self.lost = .init(0);
        self.invalid = .init(false);
        if (builtin.is_test) self.test_clock = null;
    }
    /// Internal owner seam: caller has already validated config, all 3 owners,
    /// Control/Worker exclusion and the real renderer quiescence token.
    pub fn configureOwned(self: *Owner, config: Config, scope: Scope, clock: ?metrics.Clock, clock_failed: bool) void {
        std.debug.assert(!self.configured and (!config.enabled or config.run_id != 0));
        self.configured = true;
        self.enabled = config.enabled;
        self.run_id = config.run_id;
        self.scope = scope;
        self.clock = clock;
        self.invalid.store(config.enabled and clock_failed, .release);
    }
    fn now(self: *Owner) !u64 {
        if (builtin.is_test) if (self.test_clock) |*clock| {
            if (clock.fail) return error.ClockFailure;
            const value = clock.next;
            clock.next +|= clock.step;
            return value;
        };
        return (self.clock orelse return error.ClockUnsupported).now();
    }
    pub fn begin(self: *Owner, operation: Operation, frames: u32) ?Start {
        if (!self.enabled or self.clock == null) return null;
        const nanos = self.now() catch {
            self.invalid.store(true, .release);
            return null;
        };
        return .{ .nanos = nanos, .operation = operation, .frames = frames };
    }
    /// Single producer only. This never returns a timing error into a caller's
    /// semantic control flow, and cannot wait, allocate, format or write a file.
    pub fn end(self: *Owner, start: ?Start) void {
        const value = start orelse return;
        const end_ns = self.now() catch {
            self.invalid.store(true, .release);
            return;
        };
        if (end_ns <= value.nanos) {
            self.invalid.store(true, .release);
            return;
        }
        const nanos = end_ns - value.nanos;
        const count = self.samples.load(.monotonic);
        const sum = @addWithOverflow(self.total.load(.monotonic), nanos);
        const next = @addWithOverflow(count, 1);
        self.samples.store(if (next[1] == 0) next[0] else std.math.maxInt(u64), .monotonic);
        self.total.store(if (sum[1] == 0) sum[0] else std.math.maxInt(u64), .monotonic);
        if (nanos > self.maximum.load(.monotonic)) self.maximum.store(nanos, .monotonic);
        if (sum[1] != 0 or next[1] != 0) self.invalid.store(true, .release);
        const head = self.head.load(.monotonic);
        const tail = self.tail.load(.acquire);
        if (head -% tail >= capacity or head == std.math.maxInt(u64)) {
            self.lost.store(self.lost.load(.monotonic) +| 1, .monotonic);
            self.invalid.store(true, .release);
            return;
        }
        self.storage[@intCast(head & (capacity - 1))] = .{ .run_id = self.run_id, .sequence = count, .nanos = nanos, .scope = self.scope, .operation = value.operation, .frame_count = value.frames };
        self.head.store(head + 1, .release);
    }
    /// `out` is exclusively caller-owned and must not alias any owner storage.
    /// Only the original Control thread may be the consumer. Runtime public
    /// entry holds its owner guard; no asynchronous caller may retain `self`.
    pub fn drainOwned(self: *Owner, out: []Sample) usize {
        var count: usize = 0;
        while (count < out.len) : (count += 1) {
            const tail = self.tail.load(.monotonic);
            const head = self.head.load(.acquire);
            if (tail == head) break;
            out[count] = self.storage[@intCast(tail & (capacity - 1))];
            self.tail.store(tail + 1, .release);
        }
        return count;
    }
    /// Atomic, observational (not a multi-field coherent transaction while the
    /// producer runs). Complete aggregates require actual producer quiescence.
    pub fn readOwned(self: *const Owner) Reading {
        const count = self.samples.load(.acquire);
        const invalid = self.invalid.load(.acquire);
        const tail = self.tail.load(.acquire);
        const head = self.head.load(.acquire);
        return .{ .run_id = self.run_id, .status = if (!self.enabled) .disabled else if (self.clock == null and !invalid) .unsupported else if (invalid or count == 0) .invalid else .valid, .samples = count, .total_nanos = self.total.load(.acquire), .max_nanos = self.maximum.load(.acquire), .lost = self.lost.load(.acquire), .pending = head -% tail };
    }
    pub fn initTest(self: *Owner, scope: Scope, clock: TestClock) void {
        if (!builtin.is_test) @compileError("test-only clock");
        self.initDisabledInPlace();
        self.configureOwned(.{ .enabled = true, .run_id = 7 }, scope, .{ .frequency = std.time.ns_per_s }, false);
        self.test_clock = clock;
    }
};
pub const Drain = struct { written: usize, render: Reading, control: Reading, planner: Reading };

/// Payload accounting only; enclosing owner ABI padding and constructor copies
/// are separate measurements. Default-disabled still reserves this storage.
pub const owner_storage_bytes: usize = @sizeOf(Owner);
pub const operation_scratch_bytes: usize = @sizeOf(?Start);

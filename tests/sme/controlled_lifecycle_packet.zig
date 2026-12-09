//! Strict private v2 lifecycle extension of the controlled packet codec.
//! Pointer-free values and structural history only. Nothing in this file can
//! create a native owner, ticket, quiescence token, Park, or capability.
const std = @import("std");
const f = @import("sme-stream-reload-fixture");
const C = @import("controlled_packet.zig");
const ThisModule = @This();
pub const values = C.values;
pub const codec = C.codec;
pub const grammar = C.grammar;
pub const Role = C.Role;
pub const Header = C.Header;
pub const Bootstrap = C.Bootstrap;
pub const RawClock = C.RawClock;
pub const Point = C.Point;
pub const Scan = C.Scan;
pub const ControlBinding = C.ControlBinding;
pub const CompletedIdentity = C.CompletedIdentity;
pub const Domain = C.Domain;
pub const Edge = C.Edge;
pub const ServiceSite = C.ServiceSite;
pub const Tag = C.Tag;
pub const Frame = C.Frame;
pub const publication_enabled = C.publication_enabled;
pub const block_capacity = C.block_capacity;
pub const max_frame = C.max_frame;
pub const frame_prefix = C.frame_prefix;
pub const frame_overhead = C.frame_overhead;
pub const block_prefix = C.block_prefix;
pub const max_block_calls = C.max_block_calls;
pub const max_points_per_operation = C.max_points_per_operation;
pub const max_calls = C.max_calls;
pub const max_wire_frames = C.max_wire_frames;
pub const max_expanded_points = C.max_expanded_points;
pub const service_job_slots = C.service_job_slots;
pub const service_stream_slots = C.service_stream_slots;
pub const file_limit = C.file_limit;
pub const header_bytes = C.header_bytes;
pub const hash = C.hash;
pub const decodeFrame = C.decodeFrame;
pub const decodePayload = C.decodePayload;
pub const serviceSite = C.serviceSite;
pub const runtimeSite = C.runtimeSite;

pub const Scope = C.Scope;
pub const encodeHeader = C.encodeLifecycleHeader;
pub const decodeHeader = C.decodeLifecycleHeader;
pub const State = C.StateFor(.lifecycle);
pub const Buffer = C.BufferFor(.lifecycle);
pub const Ref = u32;
pub const Purpose = enum(u8) { startup = 1, final = 2 };
pub const Kind = enum(u8) {
    start = 1,
    worker = 2,
    tick = 3,
    render = 4,
    stop = 5,
    trace_drain = 6,
    receipt_poll = 7,
    snapshot = 8,
    provider_create = 9,
    owner_create = 10,
    quiescence_acquire = 11,
    session_register = 12,
    worker_start = 13,
    load_submit = 14,
    load_poll = 15,
    load_ack = 16,
    post_load_milestone = 17,
    quiescence_release = 18,
    shutdown = 19,
    cleanup_tick = 20,
    cleanup_render = 21,
    park = 22,
    prepare_final = 23,
    resume_pending = 24,
    finalize = 25,
    destroy_empty = 26,
    stop_join_empty = 27,
    join_destroyed = 28,
    host_release = 29,
    provider_release = 30,
    initial_cleanup_tick = 31,
};
pub const OwnerCall = struct { owner: Ref };
pub const LoadCall = struct { owner: Ref, load: Ref };
pub const OwnerProviderCall = struct { owner: Ref, provider: Ref };
pub const TickCall = struct { owner: Ref, drain: u32 };
pub const DestroyedCall = struct { destroyed: Ref };
pub const Call = union(Kind) {
    start: struct { bank: Ref, state: u64 },
    worker: @FieldType(C.Call, "worker"),
    tick: @FieldType(C.Call, "tick"),
    render: @FieldType(C.Call, "render"),
    stop: struct { bank: Ref, mode: u8 = 1 },
    trace_drain: @FieldType(C.Call, "trace_drain"),
    receipt_poll: void,
    snapshot: void,
    provider_create: struct { recipe: u8 = 1 },
    owner_create: struct { provider: Ref, recipe: u8 = 1 },
    quiescence_acquire: struct { owner: Ref, purpose: Purpose },
    session_register: struct { owner: Ref, provider: Ref, token: Ref, hook_recipe: u8 = 1 },
    worker_start: OwnerCall,
    load_submit: OwnerProviderCall,
    load_poll: LoadCall,
    load_ack: LoadCall,
    post_load_milestone: struct { owner: Ref, bank: Ref },
    quiescence_release: struct { owner: Ref, token: Ref },
    shutdown: OwnerCall,
    cleanup_tick: TickCall,
    cleanup_render: struct { owner: Ref, frames: u32 = 256, channels: u16 = 2 },
    park: OwnerCall,
    prepare_final: struct { owner: Ref, token: Ref, park: Ref },
    resume_pending: struct { owner: Ref, park: Ref },
    finalize: struct { owner: Ref, capability: Ref },
    destroy_empty: struct { owner: Ref, token: Ref, park: ?Ref },
    stop_join_empty: DestroyedCall,
    join_destroyed: DestroyedCall,
    host_release: OwnerCall,
    provider_release: struct { provider: Ref },
    initial_cleanup_tick: TickCall,
};
pub const Called = struct { operation: u64, value: Call };
pub const Counts = struct {
    open_attempts: u64,
    read_attempts: u64,
    close_attempts: u64,
    opened: u64,
    closed: u64,
    live: u64,
    pub fn fromNative(actual: anytype) !Counts {
        comptime assertExactFields(@TypeOf(actual), struct {
            open_attempts: usize,
            read_attempts: usize,
            close_attempts: usize,
            opened: usize,
            closed: usize,
            live: usize,
        });
        var result: Counts = undefined;
        inline for (std.meta.fields(Counts)) |field|
            @field(result, field.name) = std.math.cast(u64, @field(actual, field.name)) orelse return error.CountOverflow;
        return result;
    }
    pub fn validate(self: Counts) !void {
        if (self.opened > self.open_attempts or self.closed > self.close_attempts or
            self.closed > self.opened or self.live != self.opened - self.closed or
            self.opened > f.resource_count) return error.CompactLifecycleResult;
    }
};
/// This is the native Session phase observation, not the summary projection.
pub const Phase = enum(u8) {
    empty = 0,
    registered = 1,
    issued = 2,
    sealing = 3,
    sealed = 4,
    borrow_ended = 5,
    destroyed = 6,
    destroyed_empty = 7,
    pub fn fromNative(actual: f.music.MusicRuntime.FinalizationTests.Session.Phase) Phase {
        return switch (actual) {
            .empty => .empty,
            .registered => .registered,
            .issued => .issued,
            .sealing => .sealing,
            .sealed => .sealed,
            .borrow_ended => .borrow_ended,
            .destroyed => .destroyed,
            .destroyed_empty => .destroyed_empty,
        };
    }
};
pub const Boundary = struct {
    owner_alive: bool,
    control_torn_down: ?bool,
    phase: Phase,
    capability_issued: bool,
    gate_stopped: bool,
    sealed_capability: ?Ref,
    report: ?values.Lifecycle.ShutdownReport,
};
pub const Capability = struct {
    capability: Ref,
    owner: Ref,
    session: Ref,
    service: Ref,
    park: Ref,
    nonce: u64,
    token: Ref,
};
pub const Destroyed = struct { destroyed: Ref, report: values.Lifecycle.ShutdownReport };
pub const PrepareTag = enum(u8) { ready = 1, destroyed = 2 };
pub const PrepareOutcome = union(PrepareTag) { ready: Capability, destroyed: Destroyed };
pub const DestroyedResult = struct { destroyed: Ref, report: values.Lifecycle.ShutdownReport, boundary: Boundary };
pub const Join = struct {
    thread_joined: bool,
    never_started: bool,
    worker_exited: bool,
    gate_stopped: bool,
    begin_attempts: u64,
    end_attempts: u64,
    ack_end_attempts: u64,
};
pub const BoundTicket = struct { request: Ref, ticket: values.Ticket };
pub const LoadTag = enum(u8) { pending = 1, ready = 2, failed = 3 };
pub const LoadStatus = union(LoadTag) {
    pending: void,
    ready: struct { bank: Ref, service: Ref, actual_bank: values.BankRef, content_hash: [32]u8 },
    failed: values.host.Failure,
};
pub const ReturnValue = union(Kind) {
    start: BoundTicket,
    worker: bool,
    tick: values.TickOutcome,
    render: u32,
    stop: BoundTicket,
    trace_drain: values.TraceDrain,
    receipt_poll: ?values.Receipt,
    snapshot: values.Status,
    provider_create: struct { provider: Ref, counts: Counts },
    owner_create: struct { owner: Ref, recipe: u8, context: u64, seed: u64 },
    quiescence_acquire: struct { token: Ref, owner: Ref, incarnation: u64 },
    session_register: struct { session: Ref, host: Ref },
    worker_start: void,
    load_submit: struct { load: Ref, ticket: values.Lifecycle.LoadTicket },
    load_poll: LoadStatus,
    load_ack: void,
    post_load_milestone: struct { bank: Ref, actual_bank: values.BankRef, bootstrap: Bootstrap },
    quiescence_release: void,
    shutdown: void,
    cleanup_tick: values.TickOutcome,
    cleanup_render: u32,
    park: struct { park: Ref, host: Ref, sequence: u64, begin_attempts: u64, end_attempts: u64, ack_end_attempts: u64 },
    prepare_final: struct { outcome: PrepareOutcome, boundary: Boundary },
    resume_pending: void,
    finalize: DestroyedResult,
    destroy_empty: DestroyedResult,
    stop_join_empty: Join,
    join_destroyed: Join,
    host_release: void,
    provider_release: struct { counts: Counts, first_error: ?values.Lifecycle.SourceError },
    initial_cleanup_tick: u32,
};
pub const Reason = enum(u32) {
    success = 0,
    invalid_state = 1,
    concurrent_control = 2,
    invalid_argument = 3,
    late_command = 4,
    command_queue_full = 5,
    invalid_mode = 6,
    out_of_memory = 7,
    buffer_too_small = 8,
    invalid_order = 9,
    runtime_stopped = 10,
    stale_asset_generation = 11,
    source_read_failed = 12,
    source_unavailable = 13,
    invalid_source = 14,
    invalid_binding = 15,
    stream_capacity = 16,
    job_capacity = 17,
    stale_stream = 18,
    drain_pending = 19,
    worker_busy = 20,
    invalid_window = 21,
    ring_full = 22,
    hash_mismatch = 23,
    resource_not_prepared = 24,
    incomplete_trace = 25,
    unsafe_frame_range = 26,
    snapshot_busy = 27,
    overflow = 28,
    invalid_handle = 29,
    unsupported_capability = 30,
    wrong_thread = 31,
    wrong_context = 32,
    invalid_music_graph = 33,
    unsupported_operation = 34,
    ticket_exhausted = 35,
    resident_transaction_busy = 36,
    unattributed_causal_operation = 37,
    source_close_failed = 38,
    load_pending = 39,
    sequence_exhausted = 40,
    invalid_epoch = 41,
    progress_pending = 42,
    thread_quota_exceeded = 43,
    system_resources = 44,
    locked_memory_limit_exceeded = 45,
    unexpected = 46,
    identity_exhausted = 47,
    unsupported_version = 48,
    unsupported_capacity = 49,
    unsupported_channel_layout = 50,
    test_late_validation = 51,
    test_before_seal = 52,
    test_after_seal = 53,
    test_after_borrow_end = 54,
    resource_limit_exceeded = 55,
    unexpected_retained_capability = 56,
    test_empty_stop = 57,
    pub fn fromError(err: anyerror) values.MappingError!Reason {
        if (values.Reason.fromError(err)) |old| {
            // Both are frozen wire enums, never native error-set ordinals.
            return @enumFromInt(@intFromEnum(old));
        } else |_| {}
        return switch (err) {
            error.SourceCloseFailed => .source_close_failed,
            error.LoadPending => .load_pending,
            error.SequenceExhausted => .sequence_exhausted,
            error.InvalidEpoch => .invalid_epoch,
            error.ProgressPending => .progress_pending,
            error.ThreadQuotaExceeded => .thread_quota_exceeded,
            error.SystemResources => .system_resources,
            error.LockedMemoryLimitExceeded => .locked_memory_limit_exceeded,
            error.Unexpected => .unexpected,
            error.IdentityExhausted => .identity_exhausted,
            error.UnsupportedVersion => .unsupported_version,
            error.UnsupportedCapacity => .unsupported_capacity,
            error.UnsupportedChannelLayout => .unsupported_channel_layout,
            error.TestLateValidation => .test_late_validation,
            error.TestBeforeSeal => .test_before_seal,
            error.TestAfterSeal => .test_after_seal,
            error.TestAfterBorrowEnd => .test_after_borrow_end,
            error.ResourceLimitExceeded => .resource_limit_exceeded,
            error.UnexpectedRetainedCapability => .unexpected_retained_capability,
            error.TestEmptyStop => .test_empty_stop,
            else => error.UnknownControlledResultError,
        };
    }
};
pub const ResultTag = C.ResultTag;
pub const Result = union(ResultTag) {
    returned: ReturnValue,
    failed: struct { kind: Kind, reason: Reason, boundary: ?Boundary = null },
};
pub const Branch = enum(u8) { loaded = 1, empty = 2 };
pub const Terminal = struct {
    wire_frames: [3]u64,
    calls: [3]u64,
    points: [3]u64,
    total_bytes: u64,
    body_hash: [32]u8,
    control_bytes: u64,
    control_chunks: u64,
    control_hash: [32]u8,
    scope: u8 = 2,
    lifecycle: u8 = 1,
    owner_destroyed: bool,
    worker_joined: bool,
    provider_closed: bool,
    branch: Branch,
    host_released: bool,
    provider_released: bool,
    startup_released: bool,
    final_released: bool,
    never_started: bool,
};
pub const LifecyclePhase = enum(u8) {
    initial = 0,
    provider_created = 1,
    owner_created = 2,
    startup_quiescent = 3,
    registered = 4,
    worker_running = 5,
    load_pending = 6,
    load_ready = 7,
    load_failed = 8,
    load_ack_ready = 9,
    load_ack_failed = 10,
    post_load = 11,
    playback = 12,
    closing = 13,
    final_quiescent = 14,
    parked = 15,
    prepare_pending = 16,
    capability_issued = 17,
    sealing = 18,
    sealed = 19,
    borrow_ended = 20,
    destroyed = 21,
    destroyed_empty = 22,
    joined = 23,
    quiescence_released = 24,
    host_released = 25,
    provider_released = 26,
};
pub const WorkerState = enum(u8) { never_started = 0, running = 1, parked = 2, joined = 3 };
pub const LoadState = enum(u8) { none = 0, pending = 1, ready = 2, failed = 3, ack_ready = 4, ack_failed = 5 };

pub fn roleFor(call: Call) Role {
    return switch (call) {
        .worker => .worker,
        .render, .cleanup_render => .render,
        else => .control,
    };
}
pub fn maintenance(call: Call) bool {
    return switch (call) {
        .trace_drain, .receipt_poll, .snapshot => true,
        else => false,
    };
}
pub fn isPlayback(call: Call) bool {
    return switch (call) {
        .start, .worker, .tick, .render, .stop => true,
        else => false,
    };
}
pub fn isChronologyTick(call: Call) bool {
    return call == .tick or call == .cleanup_tick;
}
/// Host-only lifecycle boundaries never borrow a native capture_order lane.
pub fn permitsCovered(call: Call) bool {
    return switch (call) {
        .provider_create, .owner_create, .quiescence_acquire, .session_register, .worker_start, .post_load_milestone, .quiescence_release, .park, .resume_pending, .stop_join_empty, .join_destroyed, .host_release, .provider_release => false,
        else => true,
    };
}
/// Stateless scalar checks. Lifetime/reference admission is History's job.
pub fn validateCall(call: Call, header: Header) !void {
    if (header.wire_version != 2 or header.scope != 2) return error.CompactUnsupported;
    switch (call) {
        .start => |v| if (v.bank == 0 or v.state != f.state.value()) return error.CompactCall,
        .stop => |v| if (v.bank == 0 or v.mode != 1) return error.CompactCall,
        .worker => |v| try C.validateCall(.{ .worker = v }, header),
        .tick => |v| try C.validateCall(.{ .tick = v }, header),
        .render => |v| try C.validateCall(.{ .render = v }, header),
        .trace_drain => |v| try C.validateCall(.{ .trace_drain = v }, header),
        .provider_create => |v| if (v.recipe != 1 and v.recipe != 2) return error.CompactCall,
        .owner_create => |v| if (v.recipe != 1) return error.CompactCall,
        .session_register => |v| if (v.hook_recipe != 1) return error.CompactCall,
        .cleanup_tick, .initial_cleanup_tick => |v| if (v.drain != f.rt.max_control_drain) return error.CompactCall,
        .cleanup_render => |v| if (v.frames != 256 or v.channels != 2) return error.CompactCall,
        else => {},
    }
}
fn sameRef(current: ?Ref, wanted: Ref) bool {
    return wanted != 0 and current != null and current.? == wanted;
}
pub fn reference(serial: u64) !Ref {
    if (serial == 0 or serial > max_calls) return error.CompactReference;
    return @intCast(serial);
}
fn requireNew(actual: Ref, serial: u64) !void {
    if (actual != try reference(serial)) return error.CompactReference;
}
fn validBank(header: Header, bank: values.BankRef) !void {
    if (bank.context != header.context or bank.index != 0 or bank.incarnation == 0 or bank.asset_generation == 0)
        return error.CompactIdentity;
}
fn assertExactFields(comptime Native: type, comptime Expected: type) void {
    const native = std.meta.fields(Native);
    const expected = std.meta.fields(Expected);
    if (native.len != expected.len) @compileError("lifecycle native field count changed");
    for (native, expected) |actual, wanted| {
        if (!std.mem.eql(u8, actual.name, wanted.name) or actual.type != wanted.type)
            @compileError("lifecycle native field/type changed");
    }
}

/// Structural evidence only. Actual objects and all native custody live in the
/// dispatcher. Feeding actual observations here never changes those objects.
pub const History = struct {
    provider: ?Ref = null,
    owner: ?Ref = null,
    session: ?Ref = null,
    host: ?Ref = null,
    load: ?Ref = null,
    bank: ?Ref = null,
    service: ?Ref = null,
    actual_bank: ?values.BankRef = null,
    ready_hash: ?[32]u8 = null,
    startup_token: ?Ref = null,
    final_token: ?Ref = null,
    current_park: ?Ref = null,
    capability: ?Ref = null,
    destroyed: ?Ref = null,
    source_recipe: u8 = 0,
    worker: WorkerState = .never_started,
    load_state: LoadState = .none,
    native_phase: Phase = .empty,
    owner_alive: bool = false,
    worker_start_attempted: bool = false,
    worker_ever_started: bool = false,
    worker_calls: u64 = 0,
    milestone: bool = false,
    startup_released: bool = false,
    final_released: bool = false,
    playback_started: bool = false,
    playback_stopped: bool = false,
    live_frontier: bool = false,
    closing: bool = false,
    control_torn_down: bool = false,
    prepare_pending: bool = false,
    gate_stopped: bool = false,
    sealed_capability: ?Ref = null,
    last_park_sequence: u64 = 0,
    destroyed_empty: bool = false,
    report: ?values.Lifecycle.ShutdownReport = null,
    host_released: bool = false,
    provider_released: bool = false,

    pub fn phase(self: History) LifecyclePhase {
        if (self.provider_released) return .provider_released;
        if (self.host_released) return .host_released;
        if (self.worker == .joined) {
            if (self.startup_token == null and self.final_token == null) return .quiescence_released;
            return .joined;
        }
        if (!self.owner_alive and self.destroyed != null) return if (self.destroyed_empty) .destroyed_empty else .destroyed;
        if (self.capability != null) return switch (self.native_phase) {
            .issued => .capability_issued,
            .sealing => .sealing,
            .sealed => .sealed,
            .borrow_ended => .borrow_ended,
            else => .capability_issued,
        };
        if (self.prepare_pending) return .prepare_pending;
        if (self.current_park != null) return .parked;
        if (self.final_token != null) return .final_quiescent;
        if (self.closing) return .closing;
        if (self.milestone) return if (self.startup_released) .playback else .post_load;
        switch (self.load_state) {
            .pending => return .load_pending,
            .ready => return .load_ready,
            .failed => return .load_failed,
            .ack_ready => return .load_ack_ready,
            .ack_failed => return .load_ack_failed,
            .none => {},
        }
        if (self.worker == .running) return .worker_running;
        if (self.session != null) return .registered;
        if (self.startup_token != null) return .startup_quiescent;
        if (self.owner != null) return .owner_created;
        if (self.provider != null) return .provider_created;
        return .initial;
    }
    pub fn playbackInterval(self: History) bool {
        return self.milestone and self.startup_released and !self.closing;
    }
    pub fn framesRequired(self: History, call: Call) bool {
        return switch (call) {
            .cleanup_tick, .cleanup_render => true,
            .start, .worker, .tick, .render, .stop => self.playbackInterval(),
            else => false,
        };
    }
    fn aliveOwner(self: History, owner: Ref) !void {
        if (!self.owner_alive or self.host_released or !sameRef(self.owner, owner)) return error.CompactReference;
    }
    fn controlAlive(self: History) !void {
        if (!self.owner_alive or self.session == null or self.control_torn_down or
            self.capability != null or self.host_released) return error.CompactLifecycle;
    }
    fn playback(self: History) !void {
        try self.controlAlive();
        if (!self.playbackInterval() or self.worker != .running or self.final_token != null) return error.CompactLifecycle;
    }
    fn tokenForEmpty(self: History, token: Ref) bool {
        return !self.startup_released and sameRef(self.startup_token, token) and self.final_token == null;
    }
    pub fn validateCall(self: History, header: Header, call: Call) !void {
        try ThisModule.validateCall(call, header);
        if (self.provider_released) return error.CompactLifecycle;
        // Explicit Park is the immediately preceding custody boundary for
        // prepare/empty. Only a pending resume or exact-cap retry may leave it.
        if (self.current_park != null) switch (call) {
            .prepare_final, .destroy_empty, .resume_pending, .finalize, .stop_join_empty, .join_destroyed, .quiescence_release, .host_release, .provider_release => {},
            else => return error.CompactLifecycle,
        };
        switch (call) {
            .provider_create => {
                if (self.provider != null or self.owner != null) return error.CompactLifecycle;
            },
            .owner_create => |v| {
                if (!sameRef(self.provider, v.provider) or self.owner != null or self.host_released) return error.CompactReference;
            },
            .quiescence_acquire => |v| {
                try self.aliveOwner(v.owner);
                switch (v.purpose) {
                    .startup => if (self.session != null or self.startup_token != null or self.startup_released or self.closing)
                        return error.CompactLifecycle,
                    .final => if (!self.closing or !self.milestone or !self.startup_released or
                        self.startup_token != null or self.final_token != null or self.final_released or self.capability != null)
                        return error.CompactLifecycle,
                }
            },
            .session_register => |v| {
                try self.aliveOwner(v.owner);
                if (self.session != null or !sameRef(self.provider, v.provider) or !sameRef(self.startup_token, v.token))
                    return error.CompactReference;
            },
            .worker_start => |v| {
                try self.aliveOwner(v.owner);
                if (self.session == null or self.worker != .never_started or self.worker_start_attempted or self.closing)
                    return error.CompactLifecycle;
            },
            .load_submit => |v| {
                try self.aliveOwner(v.owner);
                try self.controlAlive();
                if (!sameRef(self.provider, v.provider) or self.load != null or self.load_state != .none or
                    self.worker != .running or self.startup_token == null or self.closing) return error.CompactLifecycle;
            },
            .load_poll, .load_ack => |v| {
                try self.aliveOwner(v.owner);
                try self.controlAlive();
                if (!sameRef(self.load, v.load) or (self.load_state != .pending and self.load_state != .ready and self.load_state != .failed))
                    return error.CompactReference;
                if (call == .load_ack and self.load_state == .pending) return error.CompactLifecycle;
            },
            .post_load_milestone => |v| {
                try self.aliveOwner(v.owner);
                try self.controlAlive();
                if (self.load_state != .ack_ready or !sameRef(self.bank, v.bank) or self.milestone or
                    self.startup_token == null or self.startup_released or self.closing) return error.CompactLifecycle;
            },
            .quiescence_release => |v| {
                if (!sameRef(self.owner, v.owner) or self.host_released) return error.CompactReference;
                if (sameRef(self.startup_token, v.token)) {
                    if (self.owner_alive) {
                        if (!self.milestone or self.closing or self.worker != .running) return error.CompactLifecycle;
                    } else if (!self.destroyed_empty or self.worker != .joined) return error.CompactLifecycle;
                } else if (sameRef(self.final_token, v.token)) {
                    if (self.owner_alive or self.worker != .joined or self.destroyed_empty) return error.CompactLifecycle;
                } else return error.CompactReference;
            },
            .start => |v| {
                try self.playback();
                if (!sameRef(self.bank, v.bank) or self.playback_started) return error.CompactLifecycle;
            },
            .stop => |v| {
                try self.playback();
                if (!sameRef(self.bank, v.bank) or !self.playback_started or self.playback_stopped) return error.CompactLifecycle;
            },
            .tick, .render => {
                try self.playback();
                if (!self.playback_started) return error.CompactLifecycle;
            },
            .worker => {
                if (!self.owner_alive or self.session == null or self.worker != .running or self.capability != null or self.gate_stopped)
                    return error.CompactLifecycle;
            },
            .trace_drain, .receipt_poll, .snapshot => try self.controlAlive(),
            .shutdown => |v| {
                try self.aliveOwner(v.owner);
                try self.controlAlive();
                if (self.closing or self.worker == .parked) return error.CompactLifecycle;
            },
            .cleanup_tick, .cleanup_render => {
                const owner_ref = if (call == .cleanup_tick) call.cleanup_tick.owner else call.cleanup_render.owner;
                try self.aliveOwner(owner_ref);
                try self.controlAlive();
                if (!self.closing or !self.milestone or !self.live_frontier or !self.startup_released or self.worker != .running)
                    return error.CompactLifecycle;
                if (call == .cleanup_render and self.final_token != null) return error.CompactLifecycle;
            },
            .initial_cleanup_tick => |v| {
                try self.aliveOwner(v.owner);
                try self.controlAlive();
                if (!self.closing or self.milestone or self.live_frontier or self.startup_token == null or self.startup_released or
                    self.service != null) return error.CompactLifecycle;
            },
            .park => |v| {
                try self.aliveOwner(v.owner);
                if (!self.closing or self.worker != .running or self.current_park != null or self.capability != null or
                    (self.milestone and self.final_token == null) or (!self.milestone and self.startup_token == null) or
                    (self.load_state != .none and self.load_state != .ack_ready and self.load_state != .ack_failed))
                    return error.CompactLifecycle;
            },
            .prepare_final => |v| {
                try self.aliveOwner(v.owner);
                if (!self.closing or !self.milestone or !self.live_frontier or self.worker != .parked or
                    !sameRef(self.current_park, v.park) or !sameRef(self.final_token, v.token) or
                    self.capability != null or self.prepare_pending or self.load_state != .ack_ready)
                    return error.CompactLifecycle;
            },
            .resume_pending => |v| {
                try self.aliveOwner(v.owner);
                if (!self.prepare_pending or self.worker != .parked or !sameRef(self.current_park, v.park) or
                    self.capability != null or self.gate_stopped or self.sealed_capability != null)
                    return error.CompactLifecycle;
            },
            .finalize => |v| {
                try self.aliveOwner(v.owner);
                if (!sameRef(self.capability, v.capability) or self.worker != .parked or self.current_park == null or
                    !self.control_torn_down or !self.closing) return error.CompactLifecycle;
            },
            .destroy_empty => |v| {
                try self.aliveOwner(v.owner);
                if (!self.closing or self.milestone or self.service != null or self.capability != null or
                    !self.tokenForEmpty(v.token) or self.prepare_pending or
                    (self.load_state != .none and self.load_state != .ack_failed)) return error.CompactLifecycle;
                if (self.worker == .never_started) {
                    if (v.park != null or self.current_park != null) return error.CompactReference;
                } else if (self.worker != .parked or v.park == null or !sameRef(self.current_park, v.park.?))
                    return error.CompactReference;
            },
            .stop_join_empty, .join_destroyed => |v| {
                if (self.owner_alive or self.worker == .joined or !sameRef(self.destroyed, v.destroyed) or
                    self.destroyed_empty != (call == .stop_join_empty)) return error.CompactLifecycle;
            },
            .host_release => |v| {
                if (!sameRef(self.owner, v.owner) or self.owner_alive or self.destroyed == null or self.worker != .joined or
                    self.startup_token != null or self.final_token != null or self.host_released) return error.CompactLifecycle;
            },
            .provider_release => |v| {
                if (!sameRef(self.provider, v.provider) or !self.host_released or self.owner_alive) return error.CompactLifecycle;
            },
        }
    }
    fn ticket(self: History, header: Header, value: values.Ticket) !void {
        try value.validate();
        const bank = self.actual_bank orelse return error.CompactIdentity;
        if (value.context != header.context or !std.meta.eql(value.bank, bank)) return error.CompactIdentity;
    }
    fn tickResult(self: History, header: Header, value: values.TickOutcome) !void {
        if (value.stop_deferred) |v| try self.ticket(header, v.ticket);
        if (value.cold_start_deferred) |v| try self.ticket(header, v.ticket);
    }
    fn boundary(self: *History, value: Boundary) !void {
        if (value.owner_alive) {
            if (value.control_torn_down == null or value.report != null) return error.CompactLifecycleResult;
        } else if (value.control_torn_down != null or value.report == null) return error.CompactLifecycleResult;
        if (value.capability_issued != (self.capability != null)) return error.CompactReference;
        if (value.sealed_capability) |sealed| if (!sameRef(self.capability, sealed)) return error.CompactReference;
        switch (value.phase) {
            .empty => return error.CompactLifecycleResult,
            .registered => if (!value.owner_alive or value.capability_issued or value.gate_stopped or value.sealed_capability != null)
                return error.CompactLifecycleResult,
            .issued => if (!value.owner_alive or value.control_torn_down != true or !value.capability_issued or
                value.gate_stopped or value.sealed_capability != null) return error.CompactLifecycleResult,
            .sealing => if (!value.owner_alive or value.control_torn_down != true or !value.capability_issued or
                value.gate_stopped != (value.sealed_capability != null)) return error.CompactLifecycleResult,
            .sealed, .borrow_ended => if (!value.owner_alive or value.control_torn_down != true or !value.capability_issued or
                !value.gate_stopped or value.sealed_capability == null) return error.CompactLifecycleResult,
            .destroyed => if (value.owner_alive or !value.capability_issued or !value.gate_stopped or value.sealed_capability == null)
                return error.CompactLifecycleResult,
            .destroyed_empty => if (value.owner_alive or value.capability_issued or value.sealed_capability != null or value.gate_stopped)
                return error.CompactLifecycleResult,
        }
        if (self.control_torn_down and value.control_torn_down == false) return error.CompactLifecycleResult;
        if (self.gate_stopped and !value.gate_stopped) return error.CompactLifecycleResult;
        if (self.sealed_capability != null and !std.meta.eql(self.sealed_capability, value.sealed_capability))
            return error.CompactReference;
        if (@intFromEnum(value.phase) < @intFromEnum(self.native_phase)) return error.CompactLifecycleResult;
        self.owner_alive = value.owner_alive;
        self.control_torn_down = value.control_torn_down orelse true;
        self.native_phase = value.phase;
        self.gate_stopped = value.gate_stopped;
        self.sealed_capability = value.sealed_capability;
        self.report = value.report;
    }
    /// Commit on success only. Actual native custody must be committed by the
    /// dispatcher before calling this fallible observation validator.
    pub fn acceptResult(self: *History, header: Header, serial: u64, call: Call, result: Result) !void {
        try self.validateCall(header, call);
        _ = try reference(serial);
        var next = self.*;
        const kind = std.meta.activeTag(call);
        switch (result) {
            .failed => |failure| {
                if (failure.kind != kind or failure.reason == .success) return error.CompactResult;
                switch (call) {
                    .prepare_final, .destroy_empty => {
                        if (failure.reason != .drain_pending or failure.boundary == null or next.worker != .parked)
                            return error.CompactLifecycleFailure;
                        try next.boundary(failure.boundary.?);
                        if (!next.owner_alive or next.capability != null or next.native_phase != .registered)
                            return error.CompactLifecycleFailure;
                        next.prepare_pending = true;
                    },
                    .finalize => {
                        if (failure.reason != .drain_pending or failure.boundary == null) return error.CompactLifecycleFailure;
                        try next.boundary(failure.boundary.?);
                        if (!next.owner_alive or next.capability == null) return error.CompactLifecycleFailure;
                    },
                    .worker_start => {
                        if (failure.boundary != null) return error.CompactLifecycleFailure;
                        switch (failure.reason) {
                            .out_of_memory, .thread_quota_exceeded, .system_resources, .locked_memory_limit_exceeded, .unexpected => {},
                            else => return error.CompactLifecycleFailure,
                        }
                        next.worker_start_attempted = true;
                    },
                    else => return error.CompactLifecycleFailure,
                }
            },
            .returned => |value| {
                if (std.meta.activeTag(value) != kind) return error.CompactResult;
                switch (value) {
                    .provider_create => |v| {
                        try requireNew(v.provider, serial);
                        if (!std.meta.eql(v.counts, std.mem.zeroes(Counts))) return error.CompactLifecycleResult;
                        next.provider = v.provider;
                        next.source_recipe = call.provider_create.recipe;
                    },
                    .owner_create => |v| {
                        try requireNew(v.owner, serial);
                        if (v.recipe != call.owner_create.recipe or v.context != header.context or v.seed != header.seed)
                            return error.CompactLifecycleResult;
                        next.owner = v.owner;
                        next.owner_alive = true;
                    },
                    .quiescence_acquire => |v| {
                        try requireNew(v.token, serial);
                        if (!sameRef(next.owner, v.owner) or v.incarnation == 0) return error.CompactReference;
                        if (call.quiescence_acquire.purpose == .startup) next.startup_token = v.token else next.final_token = v.token;
                    },
                    .session_register => |v| {
                        try requireNew(v.session, serial);
                        try requireNew(v.host, serial);
                        next.session = v.session;
                        next.host = v.host;
                        next.native_phase = .registered;
                    },
                    .worker_start => {
                        next.worker_start_attempted = true;
                        next.worker_ever_started = true;
                        next.worker = .running;
                    },
                    .load_submit => |v| {
                        try requireNew(v.load, serial);
                        if (v.ticket.context != header.context or v.ticket.sequence == 0) return error.CompactIdentity;
                        next.load = v.load;
                        next.load_state = .pending;
                    },
                    .load_poll => |v| switch (v) {
                        .pending => if (next.load_state != .pending) return error.CompactLifecycleResult,
                        .failed => {
                            if (next.load_state != .pending and next.load_state != .failed) return error.CompactLifecycleResult;
                            next.load_state = .failed;
                        },
                        .ready => |ready| {
                            if (next.load_state != .pending and next.load_state != .ready) return error.CompactLifecycleResult;
                            try validBank(header, ready.actual_bank);
                            if (std.mem.allEqual(u8, &ready.content_hash, 0)) return error.CompactIdentity;
                            if (next.bank) |bank| {
                                if (ready.bank != bank or !sameRef(next.service, ready.service) or
                                    !std.meta.eql(next.actual_bank.?, ready.actual_bank) or !std.meta.eql(next.ready_hash.?, ready.content_hash))
                                    return error.CompactReference;
                            } else {
                                try requireNew(ready.bank, serial);
                                try requireNew(ready.service, serial);
                                next.bank = ready.bank;
                                next.service = ready.service;
                                next.actual_bank = ready.actual_bank;
                                next.ready_hash = ready.content_hash;
                            }
                            next.load_state = .ready;
                        },
                    },
                    .load_ack => next.load_state = if (next.load_state == .ready) .ack_ready else .ack_failed,
                    .post_load_milestone => |v| {
                        if (!sameRef(next.bank, v.bank) or !std.meta.eql(next.actual_bank.?, v.actual_bank)) return error.CompactIdentity;
                        next.milestone = true;
                    },
                    .quiescence_release => {
                        if (sameRef(next.startup_token, call.quiescence_release.token)) {
                            next.startup_token = null;
                            next.startup_released = true;
                        } else {
                            next.final_token = null;
                            next.final_released = true;
                        }
                    },
                    .start, .stop => |v| {
                        try requireNew(v.request, serial);
                        try next.ticket(header, v.ticket);
                        if (value == .start) next.playback_started = true else next.playback_stopped = true;
                    },
                    .worker => next.worker_calls += 1,
                    .tick => |v| {
                        try next.tickResult(header, v);
                        next.live_frontier = true;
                    },
                    .cleanup_tick => |v| try next.tickResult(header, v),
                    .render => |samples| if (samples != @as(u64, call.render.frames) * call.render.channels) return error.CompactResult,
                    .cleanup_render => |samples| if (samples != @as(u64, call.cleanup_render.frames) * call.cleanup_render.channels) return error.CompactResult,
                    .initial_cleanup_tick => |drained| if (drained > call.initial_cleanup_tick.drain) return error.CompactResult,
                    .trace_drain => |v| if (v.batch.input_count > call.trace_drain.inputs or v.batch.schedule_count > call.trace_drain.schedule)
                        return error.CompactResult,
                    .receipt_poll => |v| if (v) |receipt| {
                        try receipt.validate();
                        try next.ticket(header, receipt.ticket);
                    },
                    .snapshot => |v| {
                        if (v.version != 1 or v.context != header.context) return error.CompactResult;
                        if (v.bank) |bank| if (next.actual_bank == null or !std.meta.eql(next.actual_bank.?, bank)) return error.CompactIdentity;
                    },
                    .shutdown => next.closing = true,
                    .park => |v| {
                        try requireNew(v.park, serial);
                        if (!sameRef(next.host, v.host) or v.sequence <= next.last_park_sequence or
                            v.begin_attempts != next.worker_calls or v.end_attempts != next.worker_calls or v.ack_end_attempts != next.worker_calls)
                            return error.CompactLifecycleResult;
                        next.current_park = v.park;
                        next.last_park_sequence = v.sequence;
                        next.worker = .parked;
                    },
                    .prepare_final => |v| {
                        // The reviewed loaded initial-bank branch always issues
                        // a genuine capability. The other exact native union
                        // member is representable, but not this recipe's proof.
                        if (v.outcome != .ready) return error.CompactLifecycleResult;
                        const cap = v.outcome.ready;
                        try requireNew(cap.capability, serial);
                        if (!sameRef(next.owner, cap.owner) or !sameRef(next.session, cap.session) or !sameRef(next.service, cap.service) or
                            !sameRef(next.current_park, cap.park) or !sameRef(next.final_token, cap.token) or cap.nonce == 0)
                            return error.CompactReference;
                        next.capability = cap.capability;
                        try next.boundary(v.boundary);
                        if (next.native_phase != .issued or !next.owner_alive) return error.CompactLifecycleResult;
                    },
                    .resume_pending => {
                        next.current_park = null;
                        next.worker = .running;
                        next.prepare_pending = false;
                    },
                    .finalize, .destroy_empty => |v| {
                        try requireNew(v.destroyed, serial);
                        try next.boundary(v.boundary);
                        const empty = value == .destroy_empty;
                        if (next.owner_alive or next.native_phase != (if (empty) Phase.destroyed_empty else Phase.destroyed) or
                            !std.meta.eql(next.report.?, v.report)) return error.CompactLifecycleResult;
                        next.destroyed = v.destroyed;
                        next.destroyed_empty = empty;
                    },
                    .stop_join_empty, .join_destroyed => |v| {
                        if (v.thread_joined != next.worker_ever_started or v.never_started == next.worker_ever_started or
                            v.worker_exited != next.worker_ever_started or v.gate_stopped != next.worker_ever_started or
                            v.begin_attempts != next.worker_calls or v.end_attempts != next.worker_calls or v.ack_end_attempts != next.worker_calls)
                            return error.CompactLifecycleResult;
                        if (value == .join_destroyed and !v.thread_joined) return error.CompactLifecycleResult;
                        next.worker = .joined;
                        next.gate_stopped = v.gate_stopped;
                    },
                    .host_release => next.host_released = true,
                    .provider_release => |v| {
                        try v.counts.validate();
                        if (v.counts.live != 0 or v.counts.opened != v.counts.closed) return error.CompactLifecycleResult;
                        next.provider_released = true;
                    },
                }
            },
        }
        self.* = next;
    }
    pub fn validateTerminal(self: History, terminal: Terminal) !void {
        if (terminal.scope != 2 or terminal.lifecycle != 1 or !terminal.owner_destroyed or !terminal.provider_closed or
            !terminal.host_released or !terminal.provider_released or !terminal.startup_released or
            self.owner_alive or self.destroyed == null or self.worker != .joined or !self.host_released or !self.provider_released or
            self.startup_token != null or self.final_token != null or !self.startup_released or
            terminal.worker_joined != self.worker_ever_started or terminal.never_started == self.worker_ever_started or
            terminal.final_released != self.final_released or terminal.branch != (if (self.destroyed_empty) Branch.empty else Branch.loaded))
            return error.CompactTerminal;
        if (self.destroyed_empty) {
            if (self.milestone or self.capability != null or self.final_released or
                (self.load_state != .none and self.load_state != .ack_failed)) return error.CompactTerminal;
        } else if (!self.milestone or self.capability == null or !self.final_released or !self.playback_started or
            !self.playback_stopped or !self.live_frontier or self.load_state != .ack_ready) return error.CompactTerminal;
    }
};

comptime {
    @setEvalBranchQuota(100_000);
    const Binding = f.music.MusicRuntime.FinalizationTests;
    assertExactFields(Binding.HostIdentity, struct { context: *anyopaque, gate: *anyopaque, epoch: u64 });
    assertExactFields(Binding.Park, struct { host: Binding.HostIdentity, sequence: u64 });
    assertExactFields(f.rt.RuntimeRenderer.DeviceQuiescence, struct {
        renderer: *const f.rt.RuntimeRenderer,
        context: *const f.rt.ControlRuntime,
        incarnation: u64,
    });
    assertExactFields(Binding.Capability, struct {
        owner: *f.music.MusicRuntime,
        session: *Binding.Session,
        service: *f.rt.streaming.Service,
        park: Binding.Park,
        nonce: u64,
        quiescence: f.rt.RuntimeRenderer.DeviceQuiescence,
    });
    assertExactFields(Binding.Outcome, union(enum) { ready_for_final_free: Binding.Capability, destroyed: Binding.Report });
    if (@typeInfo(Binding.Session.Phase).@"enum".tag_type != u8 or
        std.meta.fields(Binding.Session.Phase).len != std.meta.fields(Phase).len)
        @compileError("native lifecycle phase shape changed");
    for (std.meta.fields(Binding.Session.Phase), std.meta.fields(Phase)) |native, wire| {
        if (!std.mem.eql(u8, native.name, wire.name)) @compileError("native lifecycle phase name changed");
    }
    for (std.meta.fields(values.Reason)) |old| {
        if (@intFromEnum(@field(Reason, old.name)) != old.value) @compileError("v1 reason meaning changed in v2");
    }
    if (codec.maxSize(Counts) != 48 or codec.maxSize(Boundary) != 28 or codec.maxSize(Capability) != 32 or
        codec.maxSize(Destroyed) != 20 or codec.maxSize(Join) != 28 or codec.maxSize(LoadStatus) != 65 or
        codec.maxSize(Called) != 33 or codec.maxSize(Result) != 330 or codec.maxSize(Terminal) != 171)
        @compileError("reviewed lifecycle payload size changed");
    for (.{ Called, Result, Terminal, Counts, Boundary, Capability, Destroyed, Join, LoadStatus }) |T| {
        if (codec.maxSize(T) + frame_overhead > max_frame) @compileError("lifecycle exceeds existing frame bound");
    }
    if (max_frame != 512 or block_capacity != 1024 * 1024 or max_block_calls != 128 or max_points_per_operation != 16_384)
        @compileError("lifecycle may not expand compact bounds");
}

fn testHeader() Header {
    var h = std.mem.zeroes(Header);
    h.wire_version = 2;
    h.scope = 2;
    h.context = 1;
    h.seed = 1;
    h.max_cuts = 2;
    return h;
}
fn testEmptyHistory(start_worker: bool) !History {
    const h = testHeader();
    var state: History = .{};
    try state.acceptResult(h, 1, .{ .provider_create = .{} }, .{ .returned = .{ .provider_create = .{ .provider = 1, .counts = std.mem.zeroes(Counts) } } });
    try state.acceptResult(h, 2, .{ .owner_create = .{ .provider = 1 } }, .{ .returned = .{ .owner_create = .{ .owner = 2, .recipe = 1, .context = 1, .seed = 1 } } });
    try state.acceptResult(h, 3, .{ .quiescence_acquire = .{ .owner = 2, .purpose = .startup } }, .{ .returned = .{ .quiescence_acquire = .{ .token = 3, .owner = 2, .incarnation = 1 } } });
    try state.acceptResult(h, 4, .{ .session_register = .{ .owner = 2, .provider = 1, .token = 3 } }, .{ .returned = .{ .session_register = .{ .session = 4, .host = 4 } } });
    if (start_worker) try state.acceptResult(h, 5, .{ .worker_start = .{ .owner = 2 } }, .{ .returned = .worker_start });
    return state;
}
fn testDestroyedBoundary() Boundary {
    return .{ .owner_alive = false, .control_torn_down = null, .phase = .destroyed_empty, .capability_issued = false, .gate_stopped = false, .sealed_capability = null, .report = .{ .sample_leases = 0, .live_instances = 0 } };
}
test "controlled lifecycle rejects forwards playback before milestone and initial chronology confusion" {
    const t = std.testing;
    const h = testHeader();
    var history: History = .{};
    try t.expectError(error.CompactReference, history.validateCall(h, .{ .owner_create = .{ .provider = 1 } }));
    history = try testEmptyHistory(true);
    try t.expectError(error.CompactLifecycle, history.validateCall(h, .{ .start = .{ .bank = 8, .state = f.state.value() } }));
    try history.acceptResult(h, 6, .{ .shutdown = .{ .owner = 2 } }, .{ .returned = .shutdown });
    try t.expect(!history.framesRequired(.{ .initial_cleanup_tick = .{ .owner = 2, .drain = f.rt.max_control_drain } }));
    try t.expectError(error.CompactLifecycle, history.validateCall(h, .{ .cleanup_tick = .{ .owner = 2, .drain = f.rt.max_control_drain } }));
    try history.acceptResult(h, 7, .{ .initial_cleanup_tick = .{ .owner = 2, .drain = f.rt.max_control_drain } }, .{ .returned = .{ .initial_cleanup_tick = 0 } });
    try t.expectError(error.CompactReference, history.validateCall(h, .{ .destroy_empty = .{ .owner = 2, .token = 3, .park = null } }));
    const before = history;
    try t.expectError(error.CompactReference, history.acceptResult(h, 8, .{ .park = .{ .owner = 2 } }, .{ .returned = .{ .park = .{
        .park = 99,
        .host = 4,
        .sequence = 1,
        .begin_attempts = 0,
        .end_attempts = 0,
        .ack_end_attempts = 0,
    } } }));
    try t.expectEqualDeep(before, history);
}
test "controlled lifecycle empty never-started branch records no invented join or final token" {
    const t = std.testing;
    const h = testHeader();
    var history = try testEmptyHistory(false);
    try history.acceptResult(h, 5, .{ .shutdown = .{ .owner = 2 } }, .{ .returned = .shutdown });
    try history.acceptResult(h, 6, .{ .initial_cleanup_tick = .{ .owner = 2, .drain = f.rt.max_control_drain } }, .{ .returned = .{ .initial_cleanup_tick = 0 } });
    try history.acceptResult(h, 7, .{ .destroy_empty = .{ .owner = 2, .token = 3, .park = null } }, .{ .returned = .{ .destroy_empty = .{
        .destroyed = 7,
        .report = .{ .sample_leases = 0, .live_instances = 0 },
        .boundary = testDestroyedBoundary(),
    } } });
    try t.expectEqual(LifecyclePhase.destroyed_empty, history.phase());
    try t.expectError(error.CompactLifecycle, history.validateCall(h, .snapshot));
    try history.acceptResult(h, 8, .{ .stop_join_empty = .{ .destroyed = 7 } }, .{ .returned = .{ .stop_join_empty = .{
        .thread_joined = false,
        .never_started = true,
        .worker_exited = false,
        .gate_stopped = false,
        .begin_attempts = 0,
        .end_attempts = 0,
        .ack_end_attempts = 0,
    } } });
    try history.acceptResult(h, 9, .{ .quiescence_release = .{ .owner = 2, .token = 3 } }, .{ .returned = .quiescence_release });
    try history.acceptResult(h, 10, .{ .host_release = .{ .owner = 2 } }, .{ .returned = .host_release });
    try history.acceptResult(h, 11, .{ .provider_release = .{ .provider = 1 } }, .{ .returned = .{ .provider_release = .{
        .counts = std.mem.zeroes(Counts),
        .first_error = null,
    } } });
    var terminal: Terminal = std.mem.zeroInit(Terminal, .{ .branch = .empty });
    terminal.scope = 2;
    terminal.lifecycle = 1;
    terminal.owner_destroyed = true;
    terminal.provider_closed = true;
    terminal.branch = .empty;
    terminal.host_released = true;
    terminal.provider_released = true;
    terminal.startup_released = true;
    terminal.never_started = true;
    try history.validateTerminal(terminal);
    terminal.worker_joined = true;
    try t.expectError(error.CompactTerminal, history.validateTerminal(terminal));
}
test "controlled lifecycle reason mapping stays exact and v1 does not gain new errors" {
    const t = std.testing;
    try t.expectEqual(Reason.source_close_failed, try Reason.fromError(error.SourceCloseFailed));
    try t.expectEqual(Reason.resource_limit_exceeded, try Reason.fromError(error.ResourceLimitExceeded));
    try t.expectError(error.UnknownControlledResultError, Reason.fromError(error.UnreviewedLifecycleFailure));
    try t.expectError(error.UnknownControlledResultError, values.Reason.fromError(error.SourceCloseFailed));
}

test "controlled lifecycle loaded grammar requires milestone final quiescence exact capability and retained releases" {
    // Structural values only; the actual dispatcher independently obtains and
    // compares every native return before these transitions may guide cleanup.
    const t = std.testing;
    const h = testHeader();
    var history = try testEmptyHistory(true);
    const bank: values.BankRef = .{ .context = 1, .index = 0, .incarnation = 1, .asset_generation = 1 };
    const report: values.Lifecycle.ShutdownReport = .{ .sample_leases = 0, .live_instances = 0 };
    try history.acceptResult(h, 6, .{ .load_submit = .{ .owner = 2, .provider = 1 } }, .{ .returned = .{ .load_submit = .{ .load = 6, .ticket = .{ .context = 1, .sequence = 1 } } } });
    try history.acceptResult(h, 7, .{ .worker = .{} }, .{ .returned = .{ .worker = true } });
    try history.acceptResult(h, 8, .{ .load_poll = .{ .owner = 2, .load = 6 } }, .{ .returned = .{ .load_poll = .{ .ready = .{
        .bank = 8,
        .service = 8,
        .actual_bank = bank,
        .content_hash = @splat(1),
    } } } });
    try history.acceptResult(h, 9, .{ .load_ack = .{ .owner = 2, .load = 6 } }, .{ .returned = .load_ack });
    try t.expectError(error.CompactLifecycle, history.validateCall(h, .{ .quiescence_release = .{ .owner = 2, .token = 3 } }));
    try history.acceptResult(h, 10, .{ .post_load_milestone = .{ .owner = 2, .bank = 8 } }, .{ .returned = .{ .post_load_milestone = .{
        .bank = 8,
        .actual_bank = bank,
        .bootstrap = std.mem.zeroes(Bootstrap),
    } } });
    try t.expectError(error.CompactLifecycle, history.validateCall(h, .{ .post_load_milestone = .{ .owner = 2, .bank = 8 } }));
    try history.acceptResult(h, 11, .{ .quiescence_release = .{ .owner = 2, .token = 3 } }, .{ .returned = .quiescence_release });
    try t.expectEqual(LifecyclePhase.playback, history.phase());
    try history.acceptResult(h, 12, .{ .start = .{ .bank = 8, .state = f.state.value() } }, .{ .returned = .{ .start = .{
        .request = 12,
        .ticket = .{ .context = 1, .request_id = 1, .bank = bank },
    } } });
    try t.expect(history.framesRequired(.{ .tick = .{ .drain = f.rt.max_control_drain, .allow_cut = false, .cut_limit = 0 } }));
    try history.acceptResult(h, 13, .{ .tick = .{ .drain = f.rt.max_control_drain, .allow_cut = false, .cut_limit = 0 } }, .{ .returned = .{ .tick = std.mem.zeroes(values.TickOutcome) } });
    try history.acceptResult(h, 14, .{ .stop = .{ .bank = 8 } }, .{ .returned = .{ .stop = .{
        .request = 14,
        .ticket = .{ .context = 1, .request_id = 2, .bank = bank },
    } } });
    try history.acceptResult(h, 15, .{ .shutdown = .{ .owner = 2 } }, .{ .returned = .shutdown });
    try t.expect(!history.framesRequired(.{ .worker = .{} }));
    try t.expect(history.framesRequired(.{ .cleanup_tick = .{ .owner = 2, .drain = f.rt.max_control_drain } }));
    try history.acceptResult(h, 16, .{ .cleanup_tick = .{ .owner = 2, .drain = f.rt.max_control_drain } }, .{ .returned = .{ .cleanup_tick = std.mem.zeroes(values.TickOutcome) } });
    try history.acceptResult(h, 17, .{ .quiescence_acquire = .{ .owner = 2, .purpose = .final } }, .{ .returned = .{ .quiescence_acquire = .{ .token = 17, .owner = 2, .incarnation = 2 } } });
    try t.expectError(error.CompactLifecycle, history.validateCall(h, .{ .cleanup_render = .{ .owner = 2 } }));
    try history.acceptResult(h, 18, .{ .park = .{ .owner = 2 } }, .{ .returned = .{ .park = .{
        .park = 18,
        .host = 4,
        .sequence = 1,
        .begin_attempts = 1,
        .end_attempts = 1,
        .ack_end_attempts = 1,
    } } });
    var pending = history;
    try pending.acceptResult(h, 19, .{ .prepare_final = .{ .owner = 2, .token = 17, .park = 18 } }, .{ .failed = .{
        .kind = .prepare_final,
        .reason = .drain_pending,
        .boundary = .{
            .owner_alive = true,
            .control_torn_down = true,
            .phase = .registered,
            .capability_issued = false,
            .gate_stopped = false,
            .sealed_capability = null,
            .report = null,
        },
    } });
    try t.expectEqual(LifecyclePhase.prepare_pending, pending.phase());
    try pending.acceptResult(h, 20, .{ .resume_pending = .{ .owner = 2, .park = 18 } }, .{ .returned = .resume_pending });
    try t.expectError(error.CompactLifecycle, pending.validateCall(h, .{ .cleanup_tick = .{ .owner = 2, .drain = f.rt.max_control_drain } }));
    try pending.validateCall(h, .{ .worker = .{} });
    try history.acceptResult(h, 19, .{ .prepare_final = .{ .owner = 2, .token = 17, .park = 18 } }, .{ .returned = .{ .prepare_final = .{
        .outcome = .{ .ready = .{ .capability = 19, .owner = 2, .session = 4, .service = 8, .park = 18, .nonce = 1, .token = 17 } },
        .boundary = .{ .owner_alive = true, .control_torn_down = true, .phase = .issued, .capability_issued = true, .gate_stopped = false, .sealed_capability = null, .report = null },
    } } });
    try t.expectEqual(LifecyclePhase.capability_issued, history.phase());
    try t.expectError(error.CompactLifecycle, history.validateCall(h, .{ .worker = .{} }));
    try t.expectError(error.CompactLifecycle, history.validateCall(h, .{ .resume_pending = .{ .owner = 2, .park = 18 } }));
    try t.expectError(error.CompactLifecycle, history.validateCall(h, .{ .finalize = .{ .owner = 2, .capability = 18 } }));
    try history.acceptResult(h, 20, .{ .finalize = .{ .owner = 2, .capability = 19 } }, .{ .returned = .{ .finalize = .{
        .destroyed = 20,
        .report = report,
        .boundary = .{ .owner_alive = false, .control_torn_down = null, .phase = .destroyed, .capability_issued = true, .gate_stopped = true, .sealed_capability = 19, .report = report },
    } } });
    try t.expectError(error.CompactLifecycle, history.validateCall(h, .snapshot));
    try history.acceptResult(h, 21, .{ .join_destroyed = .{ .destroyed = 20 } }, .{ .returned = .{ .join_destroyed = .{
        .thread_joined = true,
        .never_started = false,
        .worker_exited = true,
        .gate_stopped = true,
        .begin_attempts = 1,
        .end_attempts = 1,
        .ack_end_attempts = 1,
    } } });
    try history.acceptResult(h, 22, .{ .quiescence_release = .{ .owner = 2, .token = 17 } }, .{ .returned = .quiescence_release });
    try history.acceptResult(h, 23, .{ .host_release = .{ .owner = 2 } }, .{ .returned = .host_release });
    try history.acceptResult(h, 24, .{ .provider_release = .{ .provider = 1 } }, .{ .returned = .{ .provider_release = .{
        .counts = .{ .open_attempts = 16, .read_attempts = 32, .close_attempts = 16, .opened = 16, .closed = 16, .live = 0 },
        .first_error = null,
    } } });
    var terminal: Terminal = std.mem.zeroInit(Terminal, .{ .branch = .empty });
    terminal.scope = 2;
    terminal.lifecycle = 1;
    terminal.owner_destroyed = true;
    terminal.worker_joined = true;
    terminal.provider_closed = true;
    terminal.branch = .loaded;
    terminal.host_released = true;
    terminal.provider_released = true;
    terminal.startup_released = true;
    terminal.final_released = true;
    try history.validateTerminal(terminal);
}

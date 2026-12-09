//! Source-only compact controlled-replay result values. This is test evidence,
//! never a source of engine return values or production profile-8 admission.
//! Use trace.codec on these wire types, not on the native runtime types.
const std = @import("std");
const f = @import("sme-stream-reload-fixture");
pub const codec = f.music.trace.codec;
pub const host = f.music.trace.schema.context_host;
pub const BankRef = host.BankRef;
pub const Ticket = host.Ticket;
pub const Receipt = host.Receipt;
pub const PhaseReceipt = host.PhaseReceipt;
pub const NativeTickOutcome = f.music.MusicRuntime.LiveControlTickOutcomeV1;
pub const NativeStatus = f.music.MusicRuntimeStatusV1;
pub const NativeTraceDrain = f.music.MusicRetainedTraceWithProvenanceV1;
const NativeAvailability = f.music.MusicRuntime.LiveTickDeferV1;
const NativeScheduleDefer = f.music.MusicRuntime.LiveStopDeferV1;
const NativeObservation = f.rt.streaming.stream.LiveObservationDeferV1;
const NativeStreamFault = @typeInfo(@FieldType(NativeStatus, "stream_fault")).optional.child;
const NativeSourceSwitch = @typeInfo(@FieldType(NativeStatus, "source_switch")).optional.child;

pub const MappingError = error{ CountOverflow, UnknownControlledResultError };
pub const result_prefix_bytes = 5; // call kind:u8, exact native-result reason:u32.
pub const max_payload_bytes = 460;

/// Explicit protocol codes. 1..30 agree with live_tick_capture.Reason; appended
/// host errors are exact synchronous errors, never public FailureV1 categories.
/// An unknown error must poison capture in the caller, without replacing the
/// real engine return or treating an unrecorded error as a successful result.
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

    pub fn fromError(err: anyerror) MappingError!Reason {
        return switch (err) {
            error.InvalidState => .invalid_state,
            error.ConcurrentControl => .concurrent_control,
            error.InvalidArgument => .invalid_argument,
            error.LateCommand => .late_command,
            error.CommandQueueFull => .command_queue_full,
            error.InvalidMode => .invalid_mode,
            error.OutOfMemory => .out_of_memory,
            error.BufferTooSmall => .buffer_too_small,
            error.InvalidOrder => .invalid_order,
            error.RuntimeStopped => .runtime_stopped,
            error.StaleAssetGeneration => .stale_asset_generation,
            error.SourceReadFailed => .source_read_failed,
            error.SourceUnavailable => .source_unavailable,
            error.InvalidSource => .invalid_source,
            error.InvalidBinding => .invalid_binding,
            error.StreamCapacity => .stream_capacity,
            error.JobCapacity => .job_capacity,
            error.StaleStream => .stale_stream,
            error.DrainPending => .drain_pending,
            error.WorkerBusy => .worker_busy,
            error.InvalidWindow => .invalid_window,
            error.RingFull => .ring_full,
            error.HashMismatch => .hash_mismatch,
            error.ResourceNotPrepared => .resource_not_prepared,
            error.IncompleteTrace => .incomplete_trace,
            error.UnsafeFrameRange => .unsafe_frame_range,
            error.SnapshotBusy => .snapshot_busy,
            error.Overflow => .overflow,
            error.InvalidHandle => .invalid_handle,
            error.UnsupportedCapability => .unsupported_capability,
            error.WrongThread => .wrong_thread,
            error.WrongContext => .wrong_context,
            error.InvalidMusicGraph => .invalid_music_graph,
            error.UnsupportedOperation => .unsupported_operation,
            error.TicketExhausted => .ticket_exhausted,
            error.ResidentTransactionBusy => .resident_transaction_busy,
            error.UnattributedCausalOperation => .unattributed_causal_operation,
            else => error.UnknownControlledResultError,
        };
    }
};

/// This is a wire enum conversion, not a native enum/error ordinal cast.
pub fn errorCode(err: ?anyerror) MappingError!u32 {
    return @intFromEnum(if (err) |value| try Reason.fromError(value) else Reason.success);
}
pub fn countU32(value: usize) MappingError!u32 {
    return std.math.cast(u32, value) orelse error.CountOverflow;
}
pub fn optionalReceipt(value: ?f.music.MusicRuntimeReceiptV1) ?Receipt {
    return if (value) |receipt| Receipt.fromPublic(receipt) else null;
}

pub const Handle = struct { index: u16, generation: u64 };
pub const AvailabilityStage = enum(u8) {
    entry_supply = 1,
    entry_readiness = 2,
    recovery_supply = 3,
    recovery_readiness = 4,
    background_supply = 5,
};
pub const ObservationReason = enum(u8) { odd_sequence = 1, frame_mismatch = 2, sequence_changed = 3 };
pub const ObservationOperation = enum(u8) {
    prefetch = 1,
    request = 2,
    readiness = 3,
    readiness_control_before = 4,
    readiness_control_after = 5,
};
pub const ObservationDefer = struct {
    reason: ObservationReason,
    operation: ObservationOperation,
    handle: Handle,
    requested_frame: ?u64,
    observed_frame: ?u64,
    sequence_before: ?u64,
    sequence_after: ?u64,

    pub fn fromPublic(value: NativeObservation) ObservationDefer {
        return .{
            .reason = switch (value.reason) {
                .odd_sequence => .odd_sequence,
                .frame_mismatch => .frame_mismatch,
                .sequence_changed => .sequence_changed,
            },
            .operation = switch (value.operation) {
                .prefetch => .prefetch,
                .request => .request,
                .readiness => .readiness,
                .readiness_control_before => .readiness_control_before,
                .readiness_control_after => .readiness_control_after,
            },
            .handle = .{ .index = value.handle.index, .generation = value.handle.generation },
            .requested_frame = value.requested_frame,
            .observed_frame = value.observed_frame,
            .sequence_before = value.sequence_before,
            .sequence_after = value.sequence_after,
        };
    }
};
pub const AvailabilityDefer = struct {
    stage: AvailabilityStage,
    control_tick: u64,
    accepted_control_frame: u64,
    observation: ObservationDefer,

    pub fn fromPublic(value: NativeAvailability) AvailabilityDefer {
        return .{
            .stage = switch (value.stage) {
                .entry_supply => .entry_supply,
                .entry_readiness => .entry_readiness,
                .recovery_supply => .recovery_supply,
                .recovery_readiness => .recovery_readiness,
                .background_supply => .background_supply,
            },
            .control_tick = value.control_tick,
            .accepted_control_frame = value.accepted_control_frame,
            .observation = ObservationDefer.fromPublic(value.observation),
        };
    }
};
pub const PrepareLate = struct {
    start_frame: u64,
    end_frame: u64,
    observed_horizon: u64,
    minimum_frame: u64,
};
pub const ScheduleDefer = struct {
    control_tick: u64,
    accepted_control_frame: u64,
    ticket: Ticket,
    group: Handle,
    plan_id: u64,
    prepare: PrepareLate,

    pub fn fromPublic(value: NativeScheduleDefer) ScheduleDefer {
        return .{
            .control_tick = value.control_tick,
            .accepted_control_frame = value.accepted_control_frame,
            .ticket = Ticket.fromPublic(value.ticket),
            .group = .{ .index = value.group.index, .generation = value.group.generation },
            .plan_id = value.plan_id,
            .prepare = .{
                .start_frame = value.prepare.start_frame,
                .end_frame = value.prepare.end_frame,
                .observed_horizon = value.prepare.observed_horizon,
                .minimum_frame = value.prepare.minimum_frame,
            },
        };
    }
};
pub const TickOutcome = struct {
    drained: u32,
    deferred: ?AvailabilityDefer,
    stop_deferred: ?ScheduleDefer,
    cold_start_deferred: ?ScheduleDefer,

    pub fn fromPublic(value: NativeTickOutcome) MappingError!TickOutcome {
        return .{
            .drained = try countU32(value.drained),
            .deferred = if (value.deferred) |v| AvailabilityDefer.fromPublic(v) else null,
            .stop_deferred = if (value.stop_deferred) |v| ScheduleDefer.fromPublic(v) else null,
            .cold_start_deferred = if (value.cold_start_deferred) |v| ScheduleDefer.fromPublic(v) else null,
        };
    }
};

pub const ContextKind = enum(u8) { shipping_game = 0, authoring = 1, offline = 2, debug = 3 };
pub const RuntimeState = enum(u8) {
    uninitialized = 0,
    loading_bank = 1,
    ready = 2,
    starting = 3,
    playing = 4,
    paused = 5,
    stopping = 6,
    shutting_down = 7,
    destroyed = 8,
};
pub const StreamFault = struct {
    group_index: u32,
    group_incarnation: u64,
    asset_generation: u64,
    segment: u64,
    boundary_frame: u64,
    last_sample_frame: ?u64,
    cursor: ?u64,
    loop_epoch: ?u64,
    layer: ?u16,

    pub fn fromPublic(value: NativeStreamFault) StreamFault {
        return .{
            .group_index = value.group_index,
            .group_incarnation = value.group_incarnation,
            .asset_generation = value.asset_generation,
            .segment = value.segment.value(),
            .boundary_frame = value.boundary_frame,
            .last_sample_frame = value.last_sample_frame,
            .cursor = value.cursor,
            .loop_epoch = value.loop_epoch,
            .layer = value.layer,
        };
    }
};
pub const SourceSwitch = struct {
    group_index: u32,
    group_incarnation: u64,
    asset_generation: u64,
    original_segment: u64,
    fallback_segment: u64,
    frame: u64,
    cursor: u64,
    loop_epoch: u64,
    layer: u16,
    source_incarnation: u64,

    pub fn fromPublic(value: NativeSourceSwitch) SourceSwitch {
        return .{
            .group_index = value.group_index,
            .group_incarnation = value.group_incarnation,
            .asset_generation = value.asset_generation,
            .original_segment = value.original_segment.value(),
            .fallback_segment = value.fallback_segment.value(),
            .frame = value.frame,
            .cursor = value.cursor,
            .loop_epoch = value.loop_epoch,
            .layer = value.layer,
            .source_incarnation = value.source_incarnation,
        };
    }
};
/// All 31 public StatusV1 fields, in declaration order. No content digest
/// substitutes for a status value; bank_content_hash is the original field.
pub const Status = struct {
    version: u16,
    context: u64,
    kind: ContextKind,
    state: RuntimeState,
    bank: ?BankRef,
    bank_content_hash: [32]u8,
    committed_state: u64,
    committed_segment: u64,
    render_frame: u64,
    transport_epoch: u64,
    pending: bool,
    resident_transaction_pending: bool,
    outstanding_sample_leases: u64,
    observation_sequence: u64,
    complete: bool,
    diagnostics_complete: bool,
    replay_unsupported: bool,
    trace_inputs_dropped: u64,
    trace_schedule_dropped: u64,
    trace_counter_exhausted: bool,
    dropped_observations: u64,
    stream_fault: ?StreamFault,
    stream_fault_count: u64,
    stream_fault_details_dropped: u64,
    stream_fault_group_retirement_pending: bool,
    degraded: bool,
    rendering_segment: u64,
    source_incarnation: u64,
    source_switch: ?SourceSwitch,
    source_switch_count: u64,
    source_switch_retirement_pending: bool,

    pub fn fromPublic(value: NativeStatus) Status {
        return .{
            .version = value.version,
            .context = value.context,
            .kind = switch (value.kind) {
                .shipping_game => .shipping_game,
                .authoring => .authoring,
                .offline => .offline,
                .debug => .debug,
            },
            .state = switch (value.state) {
                .uninitialized => .uninitialized,
                .loading_bank => .loading_bank,
                .ready => .ready,
                .starting => .starting,
                .playing => .playing,
                .paused => .paused,
                .stopping => .stopping,
                .shutting_down => .shutting_down,
                .destroyed => .destroyed,
            },
            .bank = if (value.bank) |v| BankRef.fromPublic(v) else null,
            .bank_content_hash = value.bank_content_hash,
            .committed_state = value.committed_state.value(),
            .committed_segment = value.committed_segment.value(),
            .render_frame = value.render_frame,
            .transport_epoch = value.transport_epoch,
            .pending = value.pending,
            .resident_transaction_pending = value.resident_transaction_pending,
            .outstanding_sample_leases = value.outstanding_sample_leases,
            .observation_sequence = value.observation_sequence,
            .complete = value.complete,
            .diagnostics_complete = value.diagnostics_complete,
            .replay_unsupported = value.replay_unsupported,
            .trace_inputs_dropped = value.trace_inputs_dropped,
            .trace_schedule_dropped = value.trace_schedule_dropped,
            .trace_counter_exhausted = value.trace_counter_exhausted,
            .dropped_observations = value.dropped_observations,
            .stream_fault = if (value.stream_fault) |v| StreamFault.fromPublic(v) else null,
            .stream_fault_count = value.stream_fault_count,
            .stream_fault_details_dropped = value.stream_fault_details_dropped,
            .stream_fault_group_retirement_pending = value.stream_fault_group_retirement_pending,
            .degraded = value.degraded,
            .rendering_segment = value.rendering_segment.value(),
            .source_incarnation = value.source_incarnation,
            .source_switch = if (value.source_switch) |v| SourceSwitch.fromPublic(v) else null,
            .source_switch_count = value.source_switch_count,
            .source_switch_retirement_pending = value.source_switch_retirement_pending,
        };
    }
};

pub const TraceBatch = struct {
    input_begin: u64,
    input_count: u32,
    schedule_begin: u64,
    schedule_count: u32,
    inputs_dropped: u64,
    schedule_dropped: u64,
    counter_exhausted: bool,
};
pub const ReplayContract = enum(u8) { existing_contract = 0, live_chronology_v1 = 1 };
pub const LiveCapture = enum(u8) { not_applicable = 0, unavailable = 1 };
pub const HistoryRequirements = struct { replay_contract: ReplayContract, live_capture: LiveCapture };
pub const TraceDrain = struct {
    batch: TraceBatch,
    requirements: HistoryRequirements,

    pub fn fromPublic(value: NativeTraceDrain) MappingError!TraceDrain {
        return .{
            .batch = .{
                .input_begin = value.batch.input_begin,
                .input_count = try countU32(value.batch.input_count),
                .schedule_begin = value.batch.schedule_begin,
                .schedule_count = try countU32(value.batch.schedule_count),
                .inputs_dropped = value.batch.inputs_dropped,
                .schedule_dropped = value.batch.schedule_dropped,
                .counter_exhausted = value.batch.counter_exhausted,
            },
            .requirements = .{
                .replay_contract = switch (value.requirements.replay_contract) {
                    .existing_contract => .existing_contract,
                    .live_chronology_v1 => .live_chronology_v1,
                },
                .live_capture = switch (value.requirements.live_capture) {
                    .not_applicable => .not_applicable,
                    .unavailable => .unavailable,
                },
            },
        };
    }
};

/// Exact pointer-free observations needed by the next same-fixture lifecycle
/// slice. These types do not extend the v1 Call/ReturnValue grammar. In
/// particular there is no toPublic capability/ticket factory or replay grant.
pub const Lifecycle = struct {
    pub const LoadTicket = struct {
        context: u64,
        sequence: u64,
        pub fn fromPublic(value: f.music.MusicLoadTicketV1) LoadTicket {
            return .{ .context = value.context, .sequence = value.sequence };
        }
    };
    pub const LoadTag = enum(u8) { pending = 1, ready = 2, failed = 3 };
    pub const LoadReady = struct { bank: BankRef, content_hash: [32]u8 };
    pub const LoadStatus = union(LoadTag) {
        pending: void,
        ready: LoadReady,
        failed: host.Failure,
        pub fn fromPublic(value: f.music.MusicLoadStatusV1) LoadStatus {
            return switch (value) {
                .pending => .pending,
                .ready => |ready| .{ .ready = .{ .bank = BankRef.fromPublic(ready.bank), .content_hash = ready.content_hash } },
                .failed => |failure| .{ .failed = host.Failure.fromPublic(failure) },
            };
        }
    };
    pub const SourceRequest = struct {
        bank_hash: [32]u8,
        asset_generation: u64,
        sound_id: u64,
        encoded_hash: [32]u8,
        encoded_bytes: u64,
        pub fn fromPublic(value: f.music.MusicSourceProviderV1.Request) SourceRequest {
            return .{ .bank_hash = value.bank_hash, .asset_generation = value.asset_generation, .sound_id = value.sound_id, .encoded_hash = value.encoded_hash, .encoded_bytes = value.encoded_bytes };
        }
    };
    pub const SourceOpened = struct {
        token: u64,
        encoded_bytes: u64,
        pub fn fromPublic(value: f.music.MusicSourceProviderV1.Opened) SourceOpened {
            return .{ .token = value.token, .encoded_bytes = value.encoded_bytes };
        }
    };
    // Source-close failure must retain its exact category. Do not coalesce it
    // with read/unavailable errors or serialize a compiler error-set ordinal.
    pub const SourceError = enum(u8) {
        unavailable = 1,
        read_failed = 2,
        close_failed = 3,
        invalid_source = 4,
        pub fn fromPublic(err: f.music.MusicSourceProviderV1.Error) SourceError {
            return switch (err) {
                error.SourceUnavailable => .unavailable,
                error.SourceReadFailed => .read_failed,
                error.SourceCloseFailed => .close_failed,
                error.InvalidSource => .invalid_source,
            };
        }
    };
    pub const ShutdownReport = struct {
        sample_leases: u64,
        live_instances: u64,
        pub fn fromPublic(value: f.music.MusicRuntime.FinalizationTests.Report) ShutdownReport {
            return .{ .sample_leases = value.sample_leases, .live_instances = value.live_instances };
        }
    };
};

/// Writes one successful result value. Prefix/framing/pairing belong to the
/// caller. Decode returns wire evidence only; never inject it into the engine.
pub fn encode(output: []u8, value: anytype) codec.Error!usize {
    assertResultValue(@TypeOf(value));
    var encoder: codec.Encoder = .{ .bytes = output };
    try encoder.put(value);
    return encoder.offset;
}
pub fn decode(comptime T: type, bytes: []const u8) codec.Error!T {
    assertResultValue(T);
    var decoder: codec.Decoder = .{ .bytes = bytes };
    const value = try decoder.get(T);
    try decoder.finish();
    return value;
}
fn assertResultValue(comptime T: type) void {
    if (T != Ticket and T != bool and T != u32 and T != TickOutcome and
        T != ?Receipt and T != Status and T != TraceDrain and
        T != Lifecycle.LoadTicket and T != Lifecycle.LoadStatus and T != Lifecycle.SourceRequest and
        T != Lifecycle.SourceOpened and T != Lifecycle.SourceError and T != Lifecycle.ShutdownReport)
        @compileError("encode/decode requires a declared controlled result wire type");
}
fn assertFields(comptime Native: type, comptime Wire: type) void {
    const native = std.meta.fields(Native);
    const wire = std.meta.fields(Wire);
    if (native.len != wire.len) @compileError("native fields changed: " ++ @typeName(Native));
    for (native, wire) |n, w| {
        if (!std.mem.eql(u8, n.name, w.name)) @compileError("native field order changed: " ++ @typeName(Native));
    }
}
fn assertExactFields(comptime Native: type, comptime Expected: type) void {
    const native = std.meta.fields(Native);
    const expected = std.meta.fields(Expected);
    if (native.len != expected.len) @compileError("native lifecycle field count changed: " ++ @typeName(Native));
    for (native, expected) |actual, wanted| {
        if (!std.mem.eql(u8, actual.name, wanted.name) or actual.type != wanted.type)
            @compileError("native lifecycle field/type changed: " ++ @typeName(Native));
    }
}
fn assertEnumNames(comptime Native: type, comptime Expected: type) void {
    const native = std.meta.fields(Native);
    const expected = std.meta.fields(Expected);
    if (native.len != expected.len) @compileError("native lifecycle enum count changed: " ++ @typeName(Native));
    for (native, expected) |actual, wanted| {
        if (!std.mem.eql(u8, actual.name, wanted.name))
            @compileError("native lifecycle enum field changed: " ++ @typeName(Native));
    }
}
pub const max_tick_bytes = codec.maxSize(TickOutcome);
pub const max_status_bytes = codec.maxSize(Status);
pub const trace_drain_bytes = codec.maxSize(TraceDrain);
pub const max_receipt_bytes = codec.maxSize(?Receipt);
comptime {
    @setEvalBranchQuota(50_000);
    assertExactFields(f.music.MusicLoadTicketV1, Lifecycle.LoadTicket);
    const NativeReady = @FieldType(f.music.MusicLoadStatusV1, "ready");
    assertExactFields(f.music.MusicLoadStatusV1, union(enum) { pending: void, ready: NativeReady, failed: f.music.MusicRuntimeFailureV1 });
    assertExactFields(NativeReady, struct { bank: f.music.MusicBankRefV1, content_hash: [32]u8 });
    assertExactFields(f.music.MusicBankRefV1, struct { context: u64, handle: @FieldType(f.music.MusicBankRefV1, "handle"), asset_generation: u64 });
    assertExactFields(@FieldType(f.music.MusicBankRefV1, "handle"), struct { index: u32, generation: u32 });
    assertEnumNames(f.music.MusicRuntimeFailureV1, host.Failure);
    assertExactFields(f.music.MusicSourceProviderV1.Request, Lifecycle.SourceRequest);
    assertExactFields(f.music.MusicSourceProviderV1.Opened, Lifecycle.SourceOpened);
    assertExactFields(f.music.MusicRuntime.FinalizationTests.Report, Lifecycle.ShutdownReport);
    if (@typeInfo(f.music.MusicSourceProviderV1.Error).error_set.?.len != 4)
        @compileError("native retained source errors changed");
    if (codec.maxSize(Lifecycle.LoadTicket) != 16 or codec.maxSize(Lifecycle.LoadStatus) != 57 or
        codec.maxSize(Lifecycle.SourceRequest) != 88 or codec.maxSize(Lifecycle.SourceOpened) != 16 or
        codec.maxSize(Lifecycle.SourceError) != 1 or codec.maxSize(Lifecycle.ShutdownReport) != 16)
        @compileError("controlled lifecycle scalar layout changed");
    for (.{ Lifecycle.LoadTicket, Lifecycle.LoadStatus, Lifecycle.SourceRequest, Lifecycle.SourceOpened, Lifecycle.SourceError, Lifecycle.ShutdownReport }) |T| {
        if (result_prefix_bytes + codec.maxSize(T) > max_payload_bytes)
            @compileError("controlled lifecycle result exceeds existing payload budget");
    }
    assertFields(NativeTickOutcome, TickOutcome);
    assertFields(NativeAvailability, AvailabilityDefer);
    assertFields(NativeObservation, ObservationDefer);
    assertFields(@FieldType(NativeObservation, "handle"), Handle);
    assertFields(NativeScheduleDefer, ScheduleDefer);
    assertFields(f.music.MusicRuntime.LiveColdStartDeferV1, ScheduleDefer);
    assertFields(@FieldType(NativeScheduleDefer, "group"), Handle);
    assertFields(@FieldType(NativeScheduleDefer, "prepare"), PrepareLate);
    assertFields(NativeStatus, Status);
    assertFields(NativeStreamFault, StreamFault);
    assertFields(NativeSourceSwitch, SourceSwitch);
    assertFields(NativeTraceDrain, TraceDrain);
    assertFields(@FieldType(NativeTraceDrain, "batch"), TraceBatch);
    assertFields(@FieldType(NativeTraceDrain, "requirements"), HistoryRequirements);
    if (codec.maxSize(BankRef) != 24 or codec.maxSize(Ticket) != 40 or
        codec.maxSize(PhaseReceipt) != 57 or codec.maxSize(Receipt) != 100 or max_receipt_bytes != 101)
        @compileError("reused context-host wire value layout changed");
    if (codec.maxSize(Handle) != 10 or codec.maxSize(ObservationDefer) != 48 or
        codec.maxSize(AvailabilityDefer) != 65 or codec.maxSize(ScheduleDefer) != 106 or max_tick_bytes != 284)
        @compileError("controlled tick wire maximum changed");
    if (codec.maxSize(StreamFault) != 66 or codec.maxSize(SourceSwitch) != 70 or max_status_bytes != 328)
        @compileError("controlled complete status wire maximum changed");
    if (trace_drain_bytes != 43) @compileError("controlled trace-drain wire layout changed");
    for (.{ Ticket, bool, u32, TickOutcome, ?Receipt, Status, TraceDrain }) |T| {
        if (result_prefix_bytes + codec.maxSize(T) > max_payload_bytes)
            @compileError("controlled result exceeds 460-byte payload budget");
    }
}

test "controlled result values preserve every optional at the exact maximum" {
    const t = std.testing;
    var output: [max_payload_bytes]u8 = undefined;
    // Deliberately populate all optionals to measure the representation's upper
    // bound, without claiming that an actual tick returns all three deferrals.
    const ticket: f.music.MusicRequestTicketV1 = .{
        .context = 17,
        .request_id = 19,
        .bank = .{ .context = 17, .handle = .{ .index = 0, .generation = 3 }, .asset_generation = 23 },
    };
    const schedule: NativeScheduleDefer = .{
        .control_tick = 29,
        .accepted_control_frame = 31,
        .ticket = ticket,
        .group = .{ .index = 7, .generation = 37 },
        .plan_id = 41,
        .prepare = .{ .start_frame = 43, .end_frame = 47, .observed_horizon = 53, .minimum_frame = 59 },
    };
    const tick = try TickOutcome.fromPublic(.{
        .drained = 61,
        .deferred = .{
            .stage = .background_supply,
            .control_tick = 67,
            .accepted_control_frame = 71,
            .observation = .{
                .reason = .sequence_changed,
                .operation = .readiness_control_after,
                .handle = .{ .index = 11, .generation = 73 },
                .requested_frame = 79,
                .observed_frame = 83,
                .sequence_before = 89,
                .sequence_after = 97,
            },
        },
        .stop_deferred = schedule,
        .cold_start_deferred = schedule,
    });
    const tick_bytes = try encode(&output, tick);
    try t.expectEqual(@as(usize, 284), tick_bytes);
    try t.expectEqualDeep(tick, try decode(TickOutcome, output[0..tick_bytes]));
    try t.expectEqual(@as(u8, 5), output[5]); // presence byte then stage.

    var native: NativeStatus = std.mem.zeroes(NativeStatus);
    native.bank = ticket.bank;
    native.kind = .authoring;
    native.state = .stopping;
    native.committed_state = @enumFromInt(101);
    native.committed_segment = @enumFromInt(103);
    native.rendering_segment = @enumFromInt(107);
    native.resident_transaction_pending = true;
    native.diagnostics_complete = true;
    native.stream_fault = .{
        .group_index = 13,
        .group_incarnation = 109,
        .asset_generation = 113,
        .segment = @enumFromInt(127),
        .boundary_frame = 131,
        .last_sample_frame = 137,
        .cursor = 139,
        .loop_epoch = 149,
        .layer = 17,
    };
    native.source_switch = .{
        .group_index = 19,
        .group_incarnation = 151,
        .asset_generation = 157,
        .original_segment = @enumFromInt(163),
        .fallback_segment = @enumFromInt(167),
        .frame = 173,
        .cursor = 179,
        .loop_epoch = 181,
        .layer = 23,
        .source_incarnation = 191,
    };
    const status = Status.fromPublic(native);
    const status_bytes = try encode(&output, status);
    try t.expectEqual(@as(usize, 328), status_bytes);
    try t.expectEqualDeep(status, try decode(Status, output[0..status_bytes]));
    try t.expectEqual(@as(u64, 107), status.rendering_segment);
    try t.expectEqual(@as(u64, 127), status.stream_fault.?.segment);
    try t.expectEqual(@as(u64, 167), status.source_switch.?.fallback_segment);
    try t.expect(status.resident_transaction_pending and status.diagnostics_complete);

    const drain = try TraceDrain.fromPublic(.{
        .batch = .{
            .input_begin = 193,
            .input_count = 197,
            .schedule_begin = 199,
            .schedule_count = 211,
            .inputs_dropped = 223,
            .schedule_dropped = 227,
            .counter_exhausted = true,
        },
        .requirements = .{ .replay_contract = .live_chronology_v1, .live_capture = .unavailable },
    });
    const drain_bytes = try encode(&output, drain);
    try t.expectEqual(@as(usize, 43), drain_bytes);
    try t.expectEqualDeep(drain, try decode(TraceDrain, output[0..drain_bytes]));
    try t.expectEqual(@as(u8, 1), output[40]); // counter_exhausted.
    try t.expectEqual(@as(u8, 1), output[41]); // replay contract.
    try t.expectEqual(@as(u8, 1), output[42]); // capture unavailable.
}

test "controlled result nulls remain null and malformed bytes fail closed" {
    const t = std.testing;
    var output: [max_payload_bytes]u8 = undefined;
    const tick = try TickOutcome.fromPublic(.{ .drained = 0 });
    try t.expectEqual(@as(usize, 7), try encode(&output, tick));
    try t.expectEqualDeep(tick, try decode(TickOutcome, output[0..7]));
    output[4] = 2;
    try t.expectError(error.InvalidBoolean, decode(TickOutcome, output[0..7]));
    const absent: ?Receipt = optionalReceipt(null);
    try t.expectEqual(@as(usize, 1), try encode(&output, absent));
    try t.expectEqual(@as(?Receipt, null), try decode(?Receipt, output[0..1]));
    try t.expectError(error.TrailingBytes, decode(?Receipt, output[0..2]));
    try t.expectError(error.Truncated, decode(?Receipt, output[0..0]));
    try t.expectError(error.BufferTooSmall, encode(output[0..0], absent));
    var decoder: codec.Decoder = .{ .bytes = &.{255} };
    try t.expectError(error.InvalidEnum, decoder.get(ContextKind));
}

test "controlled result counts and synchronous errors never truncate or use ordinals" {
    const t = std.testing;
    try t.expectEqual(std.math.maxInt(u32), try countU32(std.math.maxInt(u32)));
    if (@bitSizeOf(usize) > 32) {
        const too_large: usize = @as(u64, std.math.maxInt(u32)) + 1;
        try t.expectError(error.CountOverflow, countU32(too_large));
        try t.expectError(error.CountOverflow, TickOutcome.fromPublic(.{ .drained = too_large }));
    }
    try t.expectEqual(@as(u32, 0), try errorCode(null));
    try t.expectEqual(@as(u32, 2), try errorCode(error.ConcurrentControl));
    try t.expectEqual(@as(u32, 32), try errorCode(error.WrongContext));
    try t.expectError(error.UnknownControlledResultError, errorCode(error.UnmappedControlledTestError));
}

test "controlled lifecycle load observations retain the complete actual ticket and bank" {
    const t = std.testing;
    var bytes: [max_payload_bytes]u8 = undefined;
    const ticket = Lifecycle.LoadTicket.fromPublic(.{ .context = 0x1234, .sequence = std.math.maxInt(u64) });
    const ticket_bytes = try encode(&bytes, ticket);
    try t.expectEqual(@as(usize, 16), ticket_bytes);
    try t.expectEqualDeep(ticket, try decode(Lifecycle.LoadTicket, bytes[0..ticket_bytes]));
    const ready = Lifecycle.LoadStatus.fromPublic(.{ .ready = .{
        .bank = .{ .context = 0x1234, .handle = .{ .index = 0, .generation = std.math.maxInt(u32) }, .asset_generation = std.math.maxInt(u64) },
        .content_hash = @splat(0x57),
    } });
    const ready_bytes = try encode(&bytes, ready);
    try t.expectEqual(@as(usize, 57), ready_bytes);
    try t.expectEqual(@as(u8, 2), bytes[0]);
    try t.expectEqualDeep(ready, try decode(Lifecycle.LoadStatus, bytes[0..ready_bytes]));
    const pending = Lifecycle.LoadStatus.fromPublic(.pending);
    try t.expectEqual(@as(usize, 1), try encode(&bytes, pending));
    try t.expectEqualDeep(pending, try decode(Lifecycle.LoadStatus, bytes[0..1]));
    inline for (std.meta.fields(f.music.MusicRuntimeFailureV1)) |field| {
        const failure = Lifecycle.LoadStatus.fromPublic(.{ .failed = @field(f.music.MusicRuntimeFailureV1, field.name) });
        try t.expectEqual(@as(usize, 2), try encode(&bytes, failure));
        try t.expectEqualDeep(failure, try decode(Lifecycle.LoadStatus, bytes[0..2]));
        try t.expectEqual(@as(u8, 3), bytes[0]);
    }
}

test "controlled lifecycle source and shutdown values preserve fields and exact errors" {
    const t = std.testing;
    var bytes: [max_payload_bytes]u8 = undefined;
    const request = Lifecycle.SourceRequest.fromPublic(.{ .bank_hash = @splat(0x11), .asset_generation = 23, .sound_id = 29, .encoded_hash = @splat(0x33), .encoded_bytes = 37 });
    try t.expectEqual(@as(usize, 88), try encode(&bytes, request));
    try t.expectEqualDeep(request, try decode(Lifecycle.SourceRequest, bytes[0..88]));
    const opened = Lifecycle.SourceOpened.fromPublic(.{ .token = 41, .encoded_bytes = 43 });
    try t.expectEqual(@as(usize, 16), try encode(&bytes, opened));
    try t.expectEqualDeep(opened, try decode(Lifecycle.SourceOpened, bytes[0..16]));
    const errors = .{ error.SourceUnavailable, error.SourceReadFailed, error.SourceCloseFailed, error.InvalidSource };
    inline for (errors, 1..) |err, expected| {
        const value = Lifecycle.SourceError.fromPublic(err);
        try t.expectEqual(@as(usize, 1), try encode(&bytes, value));
        try t.expectEqual(@as(u8, expected), bytes[0]);
        try t.expectEqual(value, try decode(Lifecycle.SourceError, bytes[0..1]));
    }
    const report = Lifecycle.ShutdownReport.fromPublic(.{ .sample_leases = 47, .live_instances = 53 });
    try t.expectEqual(@as(usize, 16), try encode(&bytes, report));
    try t.expectEqualDeep(report, try decode(Lifecycle.ShutdownReport, bytes[0..16]));
}

test "controlled lifecycle scalar observations reject malformed and trailing encodings" {
    const t = std.testing;
    try t.expectError(error.InvalidEnum, decode(Lifecycle.LoadStatus, &.{0}));
    try t.expectError(error.InvalidEnum, decode(Lifecycle.LoadStatus, &.{ 3, 255 }));
    try t.expectError(error.InvalidEnum, decode(Lifecycle.SourceError, &.{0}));
    try t.expectError(error.InvalidEnum, decode(Lifecycle.SourceError, &.{5}));
    try t.expectError(error.TrailingBytes, decode(Lifecycle.LoadStatus, &.{ 1, 0 }));
    try t.expectError(error.Truncated, decode(Lifecycle.LoadStatus, &.{2}));
    try t.expectError(error.Truncated, decode(Lifecycle.LoadTicket, &.{}));
    var empty: [0]u8 = .{};
    try t.expectError(error.BufferTooSmall, encode(&empty, Lifecycle.SourceError.close_failed));
}

//! Private comparison-only callback values. These bytes never supply engine
//! inputs, return values, observation reads, descriptors, or admission facts.
//! All mappings copy the synchronous callback, with no Service/Runtime rereads.
const std = @import("std");
const f = @import("sme-stream-reload-fixture");
pub const values = @import("controlled_wire_values.zig");
pub const codec = values.codec;
const trace = f.music.trace;
const stream = f.rt.streaming.stream;
const NativeAttempt = stream.LiveAcceptanceAttemptV1;
const NativeEvidence = stream.observation.Acceptance;
const NativeCut = @typeInfo(@FieldType(NativeAttempt, "cut")).optional.child;
const NativeDefer = @typeInfo(@FieldType(NativeAttempt, "deferred")).optional.child;
const NativeSelected = stream.observation.Selected;
const NativePublicationCut = stream.observation.PublicationCut;
const NativePreparation = f.music.MusicRuntime.LiveTickPreparationV1;
const NativeEvent = f.rt.ControlRuntime.LiveTickEventV1;
pub const job_slots = 48;
pub const stream_slots = 48;
pub const MappingError = error{
    ComparisonJobBound,
    ComparisonHandleBound,
    ComparisonIncompleteAcceptance,
    ComparisonNoncanonicalTail,
    ComparisonCountOverflow,
    ComparisonUnknownError,
    ComparisonUnknownNativeOrdinal,
    ComparisonUnknownFailureCode,
    ComparisonUnexpectedInput,
    ComparisonInvalidValue,
};

/// Private stable codes. Existing 1..37 meanings are reused; 38..58 extend
/// this comparison helper only, never production/compact admission.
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
    invalid_stream_profile = 38,
    capacity_overflow = 39,
    invalid_measurement = 40,
    invalid_container = 41,
    truncated_container = 42,
    container_crc_mismatch = 43,
    container_sequence_gap = 44,
    partial_packet = 45,
    chained_stream_unsupported = 46,
    unsupported_channel_mapping = 47,
    unsupported_channels = 48,
    invalid_header = 49,
    invalid_granule = 50,
    decode_failure = 51,
    encode_failure = 52,
    invalid_pcm = 53,
    seek_out_of_range = 54,
    resource_limit_exceeded = 55,
    invalid_stream_asset = 56,
    invalid_seek_index = 57,
    replay_mismatch = 58,
};
const ErrorMapping = struct { native: anyerror, wire: Reason };
const errors = [_]ErrorMapping{
    .{ .native = error.InvalidState, .wire = .invalid_state },
    .{ .native = error.ConcurrentControl, .wire = .concurrent_control },
    .{ .native = error.InvalidArgument, .wire = .invalid_argument },
    .{ .native = error.LateCommand, .wire = .late_command },
    .{ .native = error.CommandQueueFull, .wire = .command_queue_full },
    .{ .native = error.InvalidMode, .wire = .invalid_mode },
    .{ .native = error.OutOfMemory, .wire = .out_of_memory },
    .{ .native = error.BufferTooSmall, .wire = .buffer_too_small },
    .{ .native = error.InvalidOrder, .wire = .invalid_order },
    .{ .native = error.RuntimeStopped, .wire = .runtime_stopped },
    .{ .native = error.StaleAssetGeneration, .wire = .stale_asset_generation },
    .{ .native = error.SourceReadFailed, .wire = .source_read_failed },
    .{ .native = error.SourceUnavailable, .wire = .source_unavailable },
    .{ .native = error.InvalidSource, .wire = .invalid_source },
    .{ .native = error.InvalidBinding, .wire = .invalid_binding },
    .{ .native = error.StreamCapacity, .wire = .stream_capacity },
    .{ .native = error.JobCapacity, .wire = .job_capacity },
    .{ .native = error.StaleStream, .wire = .stale_stream },
    .{ .native = error.DrainPending, .wire = .drain_pending },
    .{ .native = error.WorkerBusy, .wire = .worker_busy },
    .{ .native = error.InvalidWindow, .wire = .invalid_window },
    .{ .native = error.RingFull, .wire = .ring_full },
    .{ .native = error.HashMismatch, .wire = .hash_mismatch },
    .{ .native = error.ResourceNotPrepared, .wire = .resource_not_prepared },
    .{ .native = error.IncompleteTrace, .wire = .incomplete_trace },
    .{ .native = error.UnsafeFrameRange, .wire = .unsafe_frame_range },
    .{ .native = error.SnapshotBusy, .wire = .snapshot_busy },
    .{ .native = error.Overflow, .wire = .overflow },
    .{ .native = error.InvalidHandle, .wire = .invalid_handle },
    .{ .native = error.UnsupportedCapability, .wire = .unsupported_capability },
    .{ .native = error.WrongThread, .wire = .wrong_thread },
    .{ .native = error.WrongContext, .wire = .wrong_context },
    .{ .native = error.InvalidMusicGraph, .wire = .invalid_music_graph },
    .{ .native = error.UnsupportedOperation, .wire = .unsupported_operation },
    .{ .native = error.TicketExhausted, .wire = .ticket_exhausted },
    .{ .native = error.ResidentTransactionBusy, .wire = .resident_transaction_busy },
    .{ .native = error.UnattributedCausalOperation, .wire = .unattributed_causal_operation },
    .{ .native = error.InvalidStreamProfile, .wire = .invalid_stream_profile },
    .{ .native = error.CapacityOverflow, .wire = .capacity_overflow },
    .{ .native = error.InvalidMeasurement, .wire = .invalid_measurement },
    .{ .native = error.InvalidContainer, .wire = .invalid_container },
    .{ .native = error.TruncatedContainer, .wire = .truncated_container },
    .{ .native = error.ContainerCrcMismatch, .wire = .container_crc_mismatch },
    .{ .native = error.ContainerSequenceGap, .wire = .container_sequence_gap },
    .{ .native = error.PartialPacket, .wire = .partial_packet },
    .{ .native = error.ChainedStreamUnsupported, .wire = .chained_stream_unsupported },
    .{ .native = error.UnsupportedChannelMapping, .wire = .unsupported_channel_mapping },
    .{ .native = error.UnsupportedChannels, .wire = .unsupported_channels },
    .{ .native = error.InvalidHeader, .wire = .invalid_header },
    .{ .native = error.InvalidGranule, .wire = .invalid_granule },
    .{ .native = error.DecodeFailure, .wire = .decode_failure },
    .{ .native = error.EncodeFailure, .wire = .encode_failure },
    .{ .native = error.InvalidPcm, .wire = .invalid_pcm },
    .{ .native = error.SeekOutOfRange, .wire = .seek_out_of_range },
    .{ .native = error.ResourceLimitExceeded, .wire = .resource_limit_exceeded },
    .{ .native = error.InvalidStreamAsset, .wire = .invalid_stream_asset },
    .{ .native = error.InvalidSeekIndex, .wire = .invalid_seek_index },
    .{ .native = error.ReplayMismatch, .wire = .replay_mismatch },
};

pub fn reasonFromName(name: []const u8) MappingError!Reason {
    inline for (errors) |entry| {
        if (std.mem.eql(u8, name, @errorName(entry.native))) return entry.wire;
    }
    return error.ComparisonUnknownError;
}
pub fn optionalReasonFromName(name: []const u8) MappingError!?Reason {
    return if (name.len == 0) null else try reasonFromName(name);
}
fn reasonFromError(err: anyerror) MappingError!Reason {
    inline for (errors) |entry| if (err == entry.native) return entry.wire;
    return error.ComparisonUnknownError;
}
/// Native error ordinals are recognized locally only against members of the
/// declared native stream.Error set. Never cast arbitrary integers to errors.
/// Unknown values poison capture; only the stable named code goes on wire.
pub fn nativeErrorCode(raw: u32) MappingError!Reason {
    if (raw == 0) return .success;
    inline for (@typeInfo(stream.Error).error_set.?) |field| {
        const native = @field(stream.Error, field.name);
        if (raw == @intFromError(native)) return reasonFromError(native);
    }
    return error.ComparisonUnknownNativeOrdinal;
}

fn validateReason(value: Reason, allow_success: bool, stream_only: bool) MappingError!void {
    if (value == .success) {
        if (!allow_success) return error.ComparisonInvalidValue;
        return;
    }
    if (!stream_only) return; // Decoder admits only explicit Reason members.
    inline for (@typeInfo(stream.Error).error_set.?) |field| {
        const expected = reasonFromError(@field(stream.Error, field.name)) catch unreachable;
        if (value == expected) return;
    }
    return error.ComparisonUnknownError;
}

pub const Handle = values.Handle;
pub const State = enum(u8) { free = 0, queued = 1, running = 2, completed = 3 };
fn stateFromPublic(value: stream.observation.JobState) State {
    return switch (value) {
        .free => .free,
        .queued => .queued,
        .running => .running,
        .completed => .completed,
    };
}
pub const Outcome = enum(u8) {
    not_started = 0,
    no_completion = 1,
    availability_unavailable = 2,
    ring_capacity = 3,
    publication_capacity = 4,
    accepted = 5,
    failed = 6,
};
fn outcomeFromPublic(value: stream.observation.Outcome) Outcome {
    return switch (value) {
        .not_started => .not_started,
        .no_completion => .no_completion,
        .availability_unavailable => .availability_unavailable,
        .ring_capacity => .ring_capacity,
        .publication_capacity => .publication_capacity,
        .accepted => .accepted,
        .failed => .failed,
    };
}
pub const Failure = enum(u16) { none = 0, io = 1, hash = 2, decode = 3, cancelled = 4, stale_generation = 5, invalid_window = 6 };
fn failureCodeFromPublic(raw: u16) MappingError!u16 {
    const native = std.enums.fromInt(stream.Failure, raw) orelse return error.ComparisonUnknownFailureCode;
    const value: Failure = switch (native) {
        .none => .none,
        .io => .io,
        .hash => .hash,
        .decode => .decode,
        .cancelled => .cancelled,
        .stale_generation => .stale_generation,
        .invalid_window => .invalid_window,
    };
    return @intFromEnum(value);
}
fn validateHandle(value: Handle) MappingError!void {
    if (value.index >= stream_slots) return error.ComparisonHandleBound;
}
fn handleFromPublic(value: stream.Handle) Handle {
    return .{ .index = value.index, .generation = value.generation };
}
pub const CompletedIdentity = struct {
    job: u64,
    handle: Handle,
    generation: u64,
    transport_epoch: u64,
    fn fromPublic(value: stream.observation.CompletedIdentity) CompletedIdentity {
        return .{ .job = value.job, .handle = handleFromPublic(value.handle), .generation = value.generation, .transport_epoch = value.transport_epoch };
    }
};
pub const Selected = struct {
    slot: u16,
    handle: Handle,
    descriptor: trace.schema.readiness.JobDescriptor,
    ordinal: u64,
    count: u32,
    outcome: trace.schema.Readiness,
    failure_code: u16,
    content_hash: [32]u8,
    fn fromPublic(value: NativeSelected) MappingError!Selected {
        return .{ .slot = value.slot, .handle = handleFromPublic(value.handle), .descriptor = value.descriptor, .ordinal = value.ordinal, .count = value.count, .outcome = value.outcome, .failure_code = try failureCodeFromPublic(value.failure_code), .content_hash = value.content_hash };
    }
};
pub const Availability = struct {
    attached: bool,
    requested_frame: ?u64,
    sequence_before: ?u64,
    frame: ?u64,
    consumed: ?u64,
    produced: ?u64,
    sequence_after: ?u64,
    available: ?u64,
    error_code: Reason,
    fn fromPublic(value: stream.observation.Availability) MappingError!Availability {
        return .{ .attached = value.attached, .requested_frame = value.requested_frame, .sequence_before = value.sequence_before, .frame = value.frame, .consumed = value.consumed, .produced = value.produced, .sequence_after = value.sequence_after, .available = value.available, .error_code = try nativeErrorCode(value.error_code) };
    }
};
pub const PublicationCut = struct {
    head: u64,
    tail: u64,
    capacity: u32,
    fn fromPublic(value: NativePublicationCut) MappingError!PublicationCut {
        return .{ .head = value.head, .tail = value.tail, .capacity = std.math.cast(u32, value.capacity) orelse return error.ComparisonCountOverflow };
    }
};
pub const Coordinate = @typeInfo(@FieldType(NativeEvidence, "coordinate")).optional.child;
pub const ReadCut = @typeInfo(@FieldType(NativeEvidence, "ring_writable")).optional.child;
pub const PublishObservation = @FieldType(NativeEvidence, "ring_publish");
pub const Publication = @typeInfo(@FieldType(NativeEvidence, "publication")).optional.child;
pub const Effects = stream.observation.Effects;
pub const WorkerTag = enum(u16) { worker = 2 };
pub const WorkerInput = struct {
    position: trace.schema.Position,
    payload: union(WorkerTag) { worker: trace.schema.Worker },
    fn fromPublic(value: trace.Input) MappingError!WorkerInput {
        if (value.payload != .worker) return error.ComparisonUnexpectedInput;
        return .{ .position = value.position, .payload = .{ .worker = value.payload.worker } };
    }
};
pub const Accepted = struct {
    input: WorkerInput,
    handle: Handle,
    stale: bool,
    fn fromPublic(value: stream.observation.Accepted) MappingError!Accepted {
        return .{ .input = try WorkerInput.fromPublic(value.input), .handle = handleFromPublic(value.handle), .stale = value.stale };
    }
};
pub const Evidence = struct {
    position: trace.schema.Position,
    batch_id: u64,
    runtime_attached: bool,
    replay_mode: bool,
    job_slots: u16,
    scanned: u16,
    representation_complete: bool,
    states: [job_slots]State,
    completed: [job_slots]CompletedIdentity,
    selected: ?Selected,
    availability: Availability,
    ring_capacity: ?u32,
    publication_preflight: ?PublicationCut,
    publication_commit: ?PublicationCut,
    last_batch_id: ?u64,
    next_snapshot: ?u64,
    cancel: ?bool,
    stopped: ?bool,
    generation: ?u64,
    transport_epoch: ?u64,
    stale: ?bool,
    actual_worker: ?trace.schema.Worker,
    coordinate: ?Coordinate,
    ring_produced: ?u64,
    ring_writable: ?ReadCut,
    ring_publish: PublishObservation,
    publication: ?Publication,
    outcome: Outcome,
    error_code: Reason,
    effects: Effects,
    accepted: ?Accepted,

    /// Decoded bytes are only comparison evidence. Structural checks do not
    /// impose guessed equality between separately observed native fields.
    pub fn validate(self: Evidence) MappingError!void {
        if (!self.representation_complete) return error.ComparisonIncompleteAcceptance;
        if (self.job_slots != job_slots or self.scanned > job_slots) return error.ComparisonJobBound;
        try validateReason(self.error_code, true, true);
        try validateReason(self.availability.error_code, true, true);
        for (self.completed) |identity| try validateHandle(identity.handle);
        if (self.accepted) |accepted| try validateHandle(accepted.handle);
        if (self.publication) |publication| {
            if (publication.stream_slot >= stream_slots) return error.ComparisonHandleBound;
        }
        if (self.selected) |selected| {
            try validateHandle(selected.handle);
            if (selected.slot >= job_slots) return error.ComparisonJobBound;
            _ = std.enums.fromInt(Failure, selected.failure_code) orelse return error.ComparisonUnknownFailureCode;
        }
    }

    pub fn fromPublic(value: NativeEvidence) MappingError!Evidence {
        if (!value.representation_complete) return error.ComparisonIncompleteAcceptance;
        if (value.job_slots != job_slots or value.scanned > job_slots) return error.ComparisonJobBound;
        // These are copied callback arrays, not rereads of live engine slots.
        // Every omitted native element is checked on capture and replay.
        for (value.states[job_slots..], value.completed[job_slots..]) |state, id| {
            if (state != .free or id.job != 0 or id.handle.index != 0 or id.handle.generation != 0 or
                id.generation != 0 or id.transport_epoch != 0) return error.ComparisonNoncanonicalTail;
        }
        var states: [job_slots]State = undefined;
        var completed: [job_slots]CompletedIdentity = undefined;
        for (0..job_slots) |index| {
            states[index] = stateFromPublic(value.states[index]);
            // Do not discard non-completed entries or assume their defaults.
            completed[index] = CompletedIdentity.fromPublic(value.completed[index]);
        }
        return .{
            .position = value.position,
            .batch_id = value.batch_id,
            .runtime_attached = value.runtime_attached,
            .replay_mode = value.replay_mode,
            .job_slots = @intCast(value.job_slots),
            .scanned = @intCast(value.scanned),
            .representation_complete = value.representation_complete,
            .states = states,
            .completed = completed,
            .selected = if (value.selected) |v| try Selected.fromPublic(v) else null,
            .availability = try Availability.fromPublic(value.availability),
            .ring_capacity = value.ring_capacity,
            .publication_preflight = if (value.publication_preflight) |v| try PublicationCut.fromPublic(v) else null,
            .publication_commit = if (value.publication_commit) |v| try PublicationCut.fromPublic(v) else null,
            .last_batch_id = value.last_batch_id,
            .next_snapshot = value.next_snapshot,
            .cancel = value.cancel,
            .stopped = value.stopped,
            .generation = value.generation,
            .transport_epoch = value.transport_epoch,
            .stale = value.stale,
            .actual_worker = value.actual_worker,
            .coordinate = value.coordinate,
            .ring_produced = value.ring_produced,
            .ring_writable = value.ring_writable,
            .ring_publish = value.ring_publish,
            .publication = value.publication,
            .outcome = outcomeFromPublic(value.outcome),
            .error_code = try nativeErrorCode(value.error_code),
            .effects = value.effects,
            .accepted = if (value.accepted) |v| try Accepted.fromPublic(v) else null,
        };
    }
};
pub const Cut = NativeCut;
pub const DeferReason = enum(u8) { odd_sequence = 1, sequence_changed = 2 };
pub const Defer = struct {
    reason: DeferReason,
    handle: Handle,
    observed_frame: ?u64,
    sequence_before: ?u64,
    sequence_after: ?u64,
    fn fromPublic(value: NativeDefer) Defer {
        return .{ .reason = switch (value.reason) {
            .odd_sequence => .odd_sequence,
            .sequence_changed => .sequence_changed,
        }, .handle = handleFromPublic(value.handle), .observed_frame = value.observed_frame, .sequence_before = value.sequence_before, .sequence_after = value.sequence_after };
    }
};
pub const Acceptance = struct {
    incoming: trace.schema.Position,
    cut: ?Cut,
    deferred: ?Defer,
    evidence: Evidence,
    returned_error: ?Reason,
    effective_frame: u64,
    pub fn validate(self: Acceptance) MappingError!void {
        try self.evidence.validate();
        if (self.deferred) |deferred| try validateHandle(deferred.handle);
        if (self.returned_error) |reason| try validateReason(reason, false, true);
    }
    pub fn fromParts(incoming: trace.schema.Position, cut: ?NativeCut, deferred: ?NativeDefer, evidence: NativeEvidence, returned_error_name: []const u8, effective_frame: u64) MappingError!Acceptance {
        const value: Acceptance = .{ .incoming = incoming, .cut = cut, .deferred = if (deferred) |v| Defer.fromPublic(v) else null, .evidence = try Evidence.fromPublic(evidence), .returned_error = try optionalReasonFromName(returned_error_name), .effective_frame = effective_frame };
        try value.validate();
        return value;
    }
    pub fn fromAppend(value: anytype) MappingError!Acceptance {
        return Acceptance.fromParts(value.incoming, value.cut, value.deferred, value.evidence, value.returned_error, value.effective_frame);
    }
};
pub fn fromAppend(value: anytype) MappingError!Acceptance {
    return Acceptance.fromAppend(value);
}
pub fn fromParts(incoming: trace.schema.Position, cut: ?NativeCut, deferred: ?NativeDefer, evidence: NativeEvidence, returned_error_name: []const u8, effective_frame: u64) MappingError!Acceptance {
    return Acceptance.fromParts(incoming, cut, deferred, evidence, returned_error_name, effective_frame);
}

pub const Preparation = struct {
    deferred: ?values.AvailabilityDefer,
    stop_deferred: ?values.ScheduleDefer,
    cold_start_deferred: ?values.ScheduleDefer,
    pub fn fromPublic(value: NativePreparation) Preparation {
        return .{ .deferred = if (value.deferred) |v| values.AvailabilityDefer.fromPublic(v) else null, .stop_deferred = if (value.stop_deferred) |v| values.ScheduleDefer.fromPublic(v) else null, .cold_start_deferred = if (value.cold_start_deferred) |v| values.ScheduleDefer.fromPublic(v) else null };
    }
};
pub const Phase = enum(u8) { idle = 0, collect = 1, accept = 2, prepare = 3, publish = 4 };
fn phaseFromPublic(value: f.rt.ControlRuntime.TickPhaseV1) Phase {
    return switch (value) {
        .idle => .idle,
        .collect => .collect,
        .accept => .accept,
        .prepare => .prepare,
        .publish => .publish,
    };
}
pub const FailureOrigin = enum(u8) {
    collect_owner = 1,
    accept_device = 2,
    accept_replay = 3,
    accept_drain = 4,
    prepare_owner = 5,
    prepare_failure_drain = 6,
    prepare_success_drain = 7,
    snapshot = 8,
    accept_acquire = 9,
    accept_sync = 10,
    accept_live = 11,
};
fn originFromPublic(value: f.rt.ControlRuntime.LiveTickFailureOriginV1) FailureOrigin {
    return switch (value) {
        .collect_owner => .collect_owner,
        .accept_device => .accept_device,
        .accept_replay => .accept_replay,
        .accept_drain => .accept_drain,
        .prepare_owner => .prepare_owner,
        .prepare_failure_drain => .prepare_failure_drain,
        .prepare_success_drain => .prepare_success_drain,
        .snapshot => .snapshot,
        .accept_acquire => .accept_acquire,
        .accept_sync => .accept_sync,
        .accept_live => .accept_live,
    };
}
pub const EventTag = enum(u8) {
    begin = 1,
    phase = 2,
    collect_returned = 3,
    prepare_returned = 4,
    failure = 5,
    snapshot = 6,
    publish_returned = 7,
    final_publish = 8,
    end = 9,
};
pub const TickEvent = union(EventTag) {
    begin: struct { tick: u64, entry_frame: u64 },
    phase: Phase,
    collect_returned: u64,
    prepare_returned: struct { frame: u64, value: Preparation },
    failure: struct { origin: FailureOrigin, reason: Reason },
    snapshot: bool,
    publish_returned: u64,
    final_publish: struct { exit_phase: Phase, frame: u64 },
    end: struct { frame: u64, failure: ?Reason, preparation: Preparation },
    pub fn validate(self: TickEvent) MappingError!void {
        switch (self) {
            .failure => |value| try validateReason(value.reason, false, false),
            .end => |value| if (value.failure) |reason| try validateReason(reason, false, false),
            else => {},
        }
    }
    pub fn fromPublic(value: NativeEvent) MappingError!TickEvent {
        return switch (value) {
            .begin => |v| .{ .begin = .{ .tick = v.tick, .entry_frame = v.entry_frame } },
            .phase => |v| .{ .phase = phaseFromPublic(v) },
            .collect_returned => |v| .{ .collect_returned = v },
            .prepare_returned => |v| .{ .prepare_returned = .{ .frame = v.frame, .value = Preparation.fromPublic(v.value) } },
            .failure => |v| .{ .failure = .{ .origin = originFromPublic(v.origin), .reason = try reasonFromError(v.reason) } },
            .snapshot => |v| .{ .snapshot = v },
            .publish_returned => |v| .{ .publish_returned = v },
            .final_publish => |v| .{ .final_publish = .{ .exit_phase = phaseFromPublic(v.exit_phase), .frame = v.frame } },
            .end => |v| .{ .end = .{ .frame = v.frame, .failure = if (v.failure) |err| try reasonFromError(err) else null, .preparation = Preparation.fromPublic(v.preparation) } },
        };
    }
};

/// Scalar/array widths are frozen; optionals retain one presence byte.
/// Evidence = 2684. Wrapper = 24 + 41 + 39 + 5 + 8 = 117.
pub const max_acceptance_bytes = 2801;
/// End is tag:1 + frame:8 + optional Reason:5 + Preparation:280.
/// Keep optional failure presence; the correct maximum is 294, not 293.
pub const max_tick_event_bytes = 294;

fn assertFields(comptime Native: type, comptime Wire: type) void {
    const native = std.meta.fields(Native);
    const wire = std.meta.fields(Wire);
    if (native.len != wire.len) @compileError("comparison native fields changed: " ++ @typeName(Native));
    for (native, wire) |n, w| if (!std.mem.eql(u8, n.name, w.name))
        @compileError("comparison field order changed: " ++ @typeName(Native));
}
fn assertEnum(comptime Native: type, comptime Wire: type) void {
    assertFields(Native, Wire);
}
comptime {
    @setEvalBranchQuota(100_000);
    if (stream.observation.job_capacity != 256 or f.rt.streaming.release_profile.job_capacity != job_slots or
        f.rt.streaming.release_profile.max_streams != stream_slots)
        @compileError("comparison acceptance capacity changed");
    const native_attempt_fields = std.meta.fields(NativeAttempt);
    const wire_attempt_fields = std.meta.fields(Acceptance);
    if (wire_attempt_fields.len != native_attempt_fields.len + 1) @compileError("comparison attempt fields changed");
    for (native_attempt_fields, wire_attempt_fields[0..native_attempt_fields.len]) |n, w|
        if (!std.mem.eql(u8, n.name, w.name)) @compileError("comparison attempt field order changed");
    assertFields(NativeEvidence, Evidence);
    assertFields(stream.Handle, Handle);
    assertFields(stream.observation.CompletedIdentity, CompletedIdentity);
    assertFields(NativeSelected, Selected);
    assertFields(stream.observation.Availability, Availability);
    assertFields(NativePublicationCut, PublicationCut);
    assertFields(stream.observation.Accepted, Accepted);
    assertFields(trace.Input, WorkerInput);
    assertFields(NativeDefer, Defer);
    assertFields(NativePreparation, Preparation);
    assertFields(NativeEvent, TickEvent);
    for (.{ "begin", "prepare_returned", "failure", "final_publish", "end" }) |name|
        assertFields(@FieldType(NativeEvent, name), @FieldType(TickEvent, name));
    assertEnum(stream.observation.JobState, State);
    assertEnum(stream.observation.Outcome, Outcome);
    assertEnum(stream.Failure, Failure);
    assertEnum(@FieldType(NativeDefer, "reason"), DeferReason);
    assertEnum(f.rt.ControlRuntime.TickPhaseV1, Phase);
    assertEnum(f.rt.ControlRuntime.LiveTickFailureOriginV1, FailureOrigin);
    assertEnum(std.meta.Tag(NativeEvent), EventTag);
    // Trace Worker failure_code is already a canonical trace scalar. Guard its
    // existing native producer interpretation rather than altering Input bytes.
    for (std.meta.fields(Failure)) |field| {
        if (@intFromEnum(@field(stream.Failure, field.name)) != field.value)
            @compileError("native trace failure-code interpretation changed");
    }
    for (@typeInfo(stream.Error).error_set.?) |field| {
        _ = reasonFromError(@field(stream.Error, field.name)) catch
            @compileError("comparison native error has no explicit wire code: " ++ field.name);
    }
    if (@intFromEnum(trace.schema.InputTag.worker) != @intFromEnum(WorkerTag.worker))
        @compileError("canonical worker Input tag changed");
    if (codec.maxSize(trace.schema.Position) != 24 or codec.maxSize(Handle) != 10 or
        codec.maxSize(CompletedIdentity) != 34 or codec.maxSize(trace.schema.readiness.JobDescriptor) != 73 or
        codec.maxSize(trace.schema.Worker) != 174 or codec.maxSize(WorkerInput) != 200 or
        codec.maxSize(Selected) != 132 or codec.maxSize(Availability) != 68 or
        codec.maxSize(PublicationCut) != 20 or codec.maxSize(Publication) != 197 or
        codec.maxSize(Effects) != 7 or codec.maxSize(Evidence) != 2684 or
        codec.maxSize(Acceptance) != max_acceptance_bytes)
        @compileError("comparison acceptance wire maximum changed");
    if (codec.maxSize(Preparation) != 280 or codec.maxSize(TickEvent) != max_tick_event_bytes)
        @compileError("comparison tick-event wire maximum changed");
}

// Test-only synthetic values populate every optional. They measure the schema
// bound and are not asserted to be a reachable combination of engine effects.
fn populated(comptime T: type) T {
    if (T == trace.schema.InputPayload) return .{ .worker = populated(trace.schema.Worker) };
    return switch (@typeInfo(T)) {
        .int => 1,
        .bool => true,
        .@"enum" => |info| @enumFromInt(info.fields[0].value),
        .array => |info| @splat(populated(info.child)),
        .optional => |info| populated(info.child),
        .@"struct" => |info| blk: {
            var value: T = undefined;
            inline for (info.fields) |field| @field(value, field.name) = populated(field.type);
            break :blk value;
        },
        .error_set => |fields| @field(T, fields.?[0].name),
        else => @compileError("unsupported populated comparison test type: " ++ @typeName(T)),
    };
}
fn fullNativeEvidence() NativeEvidence {
    var value = populated(NativeEvidence);
    value.job_slots = job_slots;
    value.scanned = job_slots;
    value.error_code = @intFromError(error.InvalidState);
    value.availability.error_code = @intFromError(error.InvalidState);
    for (job_slots..stream.observation.job_capacity) |index| {
        value.states[index] = .free;
        value.completed[index] = .{};
    }
    return value;
}
fn encodeTest(bytes: []u8, value: anytype) ![]const u8 {
    var encoder: codec.Encoder = .{ .bytes = bytes };
    try encoder.put(value);
    return bytes[0..encoder.offset];
}
fn roundTripTest(value: anytype, bytes: []const u8) !void {
    var decoder: codec.Decoder = .{ .bytes = bytes };
    const decoded = try decoder.get(@TypeOf(value));
    try decoder.finish();
    if (@hasDecl(@TypeOf(decoded), "validate")) try decoded.validate();
    try std.testing.expectEqualDeep(value, decoded);
}

test "comparison acceptance has exact 2801-byte all-optionals maximum" {
    const native = fullNativeEvidence();
    const value = try Acceptance.fromParts(populated(trace.schema.Position), populated(NativeCut), populated(NativeDefer), native, "InvalidState", 7);
    var buffer: [max_acceptance_bytes]u8 = undefined;
    const bytes = try encodeTest(&buffer, value);
    try std.testing.expectEqual(@as(usize, max_acceptance_bytes), bytes.len);
    try roundTripTest(value, bytes);
    const appended = try fromAppend(.{ .kind = "acceptance", .incoming = value.incoming, .cut = @as(?NativeCut, populated(NativeCut)), .deferred = @as(?NativeDefer, populated(NativeDefer)), .evidence = native, .returned_error = @as([]const u8, "InvalidState"), .effective_frame = @as(u64, 7) });
    try std.testing.expectEqualDeep(value, appended);
    var short: [max_acceptance_bytes - 1]u8 = undefined;
    try std.testing.expectError(error.BufferTooSmall, encodeTest(&short, value));
}

test "comparison acceptance retains slot 47 and rejects noncanonical slot 48 tails" {
    const t = std.testing;
    var native: NativeEvidence = .{ .job_slots = job_slots, .scanned = job_slots };
    const before = try Evidence.fromPublic(native);
    native.states[47] = .completed;
    native.completed[47] = .{ .job = 19, .handle = .{ .index = 3, .generation = 23 }, .generation = 29, .transport_epoch = 31 };
    const after = try Evidence.fromPublic(native);
    try t.expectEqual(State.free, before.states[47]);
    try t.expectEqual(State.completed, after.states[47]);
    try t.expectEqual(@as(u64, 19), after.completed[47].job);
    // A non-completed in-range identity is retained instead of reconstructed.
    native.states[47] = .free;
    try t.expectEqual(@as(u64, 19), (try Evidence.fromPublic(native)).completed[47].job);
    native.states[48] = .queued;
    try t.expectError(error.ComparisonNoncanonicalTail, Evidence.fromPublic(native));
    native.states[48] = .free;
    native.completed[48].handle.generation = 1;
    try t.expectError(error.ComparisonNoncanonicalTail, Evidence.fromPublic(native));
    native.completed[48] = .{};
    native.completed[255].transport_epoch = 1;
    try t.expectError(error.ComparisonNoncanonicalTail, Evidence.fromPublic(native));
    native.completed[255] = .{};
    native.scanned = 49;
    try t.expectError(error.ComparisonJobBound, Evidence.fromPublic(native));
    native.scanned = 48;
    native.job_slots = 49;
    try t.expectError(error.ComparisonJobBound, Evidence.fromPublic(native));
    native.job_slots = 48;
    native.representation_complete = false;
    try t.expectError(error.ComparisonIncompleteAcceptance, Evidence.fromPublic(native));
}

test "comparison errors preserve names and reject unknown native ordinals" {
    const t = std.testing;
    try t.expectEqual(Reason.success, try nativeErrorCode(0));
    try t.expectEqual(@as(?Reason, null), try optionalReasonFromName(""));
    inline for (@typeInfo(stream.Error).error_set.?) |field| {
        const native = @field(stream.Error, field.name);
        try t.expectEqual(try reasonFromName(field.name), try nativeErrorCode(@intFromError(native)));
    }
    try t.expectError(error.ComparisonUnknownNativeOrdinal, nativeErrorCode(std.math.maxInt(u32)));
    try t.expectError(error.ComparisonUnknownError, reasonFromName("UnknownComparisonErrorForTest"));
    try t.expectError(error.ComparisonUnknownError, optionalReasonFromName("UnknownComparisonErrorForTest"));
    var native: NativeEvidence = .{ .job_slots = job_slots };
    native.error_code = std.math.maxInt(u32);
    try t.expectError(error.ComparisonUnknownNativeOrdinal, Evidence.fromPublic(native));
    native.error_code = 0;
    native.availability.error_code = std.math.maxInt(u32);
    try t.expectError(error.ComparisonUnknownNativeOrdinal, Evidence.fromPublic(native));
    try t.expectError(error.ComparisonUnknownError, TickEvent.fromPublic(.{ .failure = .{ .origin = .accept_live, .reason = error.UnknownComparisonErrorForTest } }));
}

test "comparison acceptance preserves absent versus reached false and zero" {
    const t = std.testing;
    var native: NativeEvidence = .{ .job_slots = job_slots };
    const absent = try Acceptance.fromParts(populated(trace.schema.Position), null, null, native, "", 0);
    native.cancel = false;
    native.stopped = false;
    native.generation = 0;
    native.ring_produced = 0;
    native.availability.sequence_before = 0;
    const reached = try Acceptance.fromParts(populated(trace.schema.Position), null, null, native, "InvalidState", 0);
    try t.expectEqual(@as(?bool, null), absent.evidence.cancel);
    try t.expectEqual(@as(?bool, false), reached.evidence.cancel);
    try t.expectEqual(@as(?u64, 0), reached.evidence.generation);
    try t.expectEqual(@as(?Reason, null), absent.returned_error);
    try t.expectEqual(@as(?Reason, .invalid_state), reached.returned_error);
    var buffer: [max_acceptance_bytes]u8 = undefined;
    try roundTripTest(reached, try encodeTest(&buffer, reached));
}

test "comparison tick event has exact 294-byte end maximum and full preparation" {
    const t = std.testing;
    const native_preparation = populated(NativePreparation);
    const value = try TickEvent.fromPublic(.{ .end = .{ .frame = 7, .failure = error.InvalidState, .preparation = native_preparation } });
    var buffer: [max_tick_event_bytes]u8 = undefined;
    const bytes = try encodeTest(&buffer, value);
    try t.expectEqual(@as(usize, max_tick_event_bytes), bytes.len);
    try roundTripTest(value, bytes);
    var short: [max_tick_event_bytes - 1]u8 = undefined;
    try t.expectError(error.BufferTooSmall, encodeTest(&short, value));
    const no_failure = try TickEvent.fromPublic(.{ .end = .{ .frame = 7, .failure = null, .preparation = native_preparation } });
    try t.expectEqual(@as(?Reason, null), no_failure.end.failure);
    try t.expectEqualDeep(value.end.preparation, no_failure.end.preparation);
}

test "comparison tick event retains differing outer prepare and end preparation fields" {
    const t = std.testing;
    var native_preparation = populated(NativePreparation);
    native_preparation.deferred.?.accepted_control_frame = 101;
    native_preparation.stop_deferred.?.accepted_control_frame = 103;
    native_preparation.cold_start_deferred.?.accepted_control_frame = 107;
    const prepared = try TickEvent.fromPublic(.{ .prepare_returned = .{ .frame = 97, .value = native_preparation } });
    try t.expectEqual(@as(u64, 97), prepared.prepare_returned.frame);
    try t.expectEqual(@as(u64, 101), prepared.prepare_returned.value.deferred.?.accepted_control_frame);
    native_preparation.deferred.?.accepted_control_frame = 109;
    native_preparation.stop_deferred.?.prepare.minimum_frame = 113;
    const ended = try TickEvent.fromPublic(.{ .end = .{ .frame = 127, .failure = error.InvalidState, .preparation = native_preparation } });
    try t.expectEqual(@as(u64, 127), ended.end.frame);
    try t.expectEqual(@as(u64, 109), ended.end.preparation.deferred.?.accepted_control_frame);
    try t.expectEqual(@as(u64, 113), ended.end.preparation.stop_deferred.?.prepare.minimum_frame);
    var buffer: [max_tick_event_bytes]u8 = undefined;
    try roundTripTest(prepared, try encodeTest(&buffer, prepared));
    try roundTripTest(ended, try encodeTest(&buffer, ended));
}

test "comparison decoded values reject invalid bounded shapes and success errors" {
    const t = std.testing;
    var value = try Acceptance.fromParts(populated(trace.schema.Position), null, null, .{ .job_slots = job_slots }, "", 0);
    try value.validate();
    value.evidence.scanned = 49;
    try t.expectError(error.ComparisonJobBound, value.validate());
    value.evidence.scanned = 0;
    value.evidence.error_code = .wrong_context;
    try t.expectError(error.ComparisonUnknownError, value.validate());
    value.evidence.error_code = .success;
    value.evidence.completed[47].handle.index = 48;
    try t.expectError(error.ComparisonHandleBound, value.validate());
    value.evidence.completed[47].handle.index = 0;
    value.deferred = populated(Defer);
    value.deferred.?.handle.index = 48;
    try t.expectError(error.ComparisonHandleBound, value.validate());
    value.deferred = null;
    value.evidence.publication = populated(Publication);
    value.evidence.publication.?.stream_slot = 48;
    try t.expectError(error.ComparisonHandleBound, value.validate());
    value.evidence.publication = null;
    value.returned_error = .success;
    try t.expectError(error.ComparisonInvalidValue, value.validate());
    var event: TickEvent = .{ .end = .{ .frame = 0, .failure = .success, .preparation = Preparation.fromPublic(.{}) } };
    try t.expectError(error.ComparisonInvalidValue, event.validate());
    event.end.failure = null;
    try event.validate();
}

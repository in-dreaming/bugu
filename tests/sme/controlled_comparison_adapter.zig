//! Private comparison-only append mappings. No decoded value drives the owner.
const std = @import("std");
const f = @import("sme-stream-reload-fixture");
const C = @import("controlled_packet.zig");
const S = @import("controlled_comparison.zig");
const V = C.values;
const A = @import("controlled_comparison_values.zig");
const trace = f.music.trace;
const codec = trace.codec;

pub const Phase = enum(u8) { idle = 0, collect = 1, accept = 2, prepare = 3, publish = 4 };
pub const AcceptanceStage = enum(u8) { before_scan = 1, before_job_state = 2, after_job_state = 3, after_scan = 4, before_accept_job = 5, after_accept_job = 6, before_visibility_poll = 7, after_visibility_poll = 8 };
pub const Frontier = struct { phase: Phase, observed: u64, effective: u64 };
pub const Pcm = struct { nested_direct_render: bool, bits: [512]u32 };
pub const Headroom = struct { index: u16, generation: u64, visible: u64, consumed: u64, stopped: bool };
pub const Headrooms = struct { facts: [4]Headroom, ready: bool };
pub const Hook = struct { stage: AcceptanceStage, index: u16 };
pub const AfterScan = struct { occurrence: u64, completed: u16, first_job: u64, first_ordinal: u64, state: V.RuntimeState };
pub const RenderBegin = struct { frames: u32, channels: u16 };
pub const HostBegin = struct { sequence: u64, operation: C.Kind, argument: u64, frame: u64 };

fn phase(value: f.rt.ControlRuntime.TickPhaseV1) Phase {
    return switch (value) {
        .idle => .idle,
        .collect => .collect,
        .accept => .accept,
        .prepare => .prepare,
        .publish => .publish,
    };
}
fn stage(value: f.rt.streaming.stream.AcceptanceStage) AcceptanceStage {
    return switch (value) {
        .before_scan => .before_scan,
        .before_job_state => .before_job_state,
        .after_job_state => .after_job_state,
        .after_scan => .after_scan,
        .before_accept_job => .before_accept_job,
        .after_accept_job => .after_accept_job,
        .before_visibility_poll => .before_visibility_poll,
        .after_visibility_poll => .after_visibility_poll,
    };
}
fn runtimeState(value: @FieldType(f.music.MusicRuntimeStatusV1, "state")) V.RuntimeState {
    return switch (value) {
        .uninitialized => .uninitialized,
        .loading_bank => .loading_bank,
        .ready => .ready,
        .starting => .starting,
        .playing => .playing,
        .paused => .paused,
        .stopping => .stopping,
        .shutting_down => .shutting_down,
        .destroyed => .destroyed,
    };
}
fn kind(value: anytype) C.Kind {
    return switch (value) {
        .start => .start,
        .worker => .worker,
        .tick => .tick,
        .render => .render,
        .stop => .stop,
        .terminal => unreachable,
    };
}
fn count16(value: usize) !u16 {
    return std.math.cast(u16, value) orelse error.ComparisonCount;
}

fn exactFields(comptime T: type, comptime names: anytype) void {
    const fields = std.meta.fields(T);
    if (fields.len != names.len) @compileError("comparison append fields changed: " ++ @typeName(T));
    inline for (fields, names) |field, name| if (!std.mem.eql(u8, field.name, name))
        @compileError("comparison append field order changed: " ++ @typeName(T));
}
fn exactTypes(comptime Actual: type, comptime Expected: type) void {
    const actual = std.meta.fields(Actual);
    const expected = std.meta.fields(Expected);
    if (actual.len != expected.len) @compileError("covered comparison fields changed: " ++ @typeName(Actual));
    inline for (actual, expected) |a, e| {
        if (!std.mem.eql(u8, a.name, e.name) or a.type != e.type)
            @compileError("covered comparison field type changed: " ++ @typeName(Actual) ++ "." ++ a.name);
    }
}
/// Compile-time coverage only. No native value, callback, or recipe is changed.
/// The covered payload itself remains compared in the compact stream.
pub fn coveredShape(comptime tag: S.Tag, comptime T: type) void {
    const stream = f.rt.streaming.stream;
    switch (tag) {
        .raw_clock => {
            exactFields(T, .{ "kind", "value" });
            const NativeClock = @FieldType(T, "value");
            exactTypes(NativeClock, struct { operation: u64, stage: stream.WorkerClockStage, job: u64, sample: stream.OfflineClockSample });
            exactTypes(stream.OfflineClockSample, struct { value: u64, available: bool, error_code: u32 });
            exactFields(stream.WorkerClockStage, .{ "begin", "end" });
        },
        .service_checkpoint, .runtime_readiness_checkpoint => {
            exactFields(T, .{ "kind", "role", "ordinal", "value" });
            if (@FieldType(T, "ordinal") != u64) @compileError("covered comparison ordinal type changed");
            // Native fixture order is C/R/W; compact conversion stays explicit.
            exactFields(@FieldType(T, "role"), .{ "control", "render", "worker" });
            const NativePoint = if (tag == .service_checkpoint) stream.OfflineCheckpoint else f.rt.CausalReplayPoint;
            if (@FieldType(T, "value") != NativePoint) @compileError("covered comparison checkpoint type changed");
            exactTypes(NativePoint, struct {
                site: if (tag == .service_checkpoint) stream.OfflineSite else f.rt.CausalReplaySite,
                edge: @FieldType(NativePoint, "edge"),
                index: u64,
                generation: u64,
                value: u64,
            });
            exactFields(@FieldType(NativePoint, "edge"), .{ "before", "after" });
        },
        else => @compileError("coveredShape requires a covered append"),
    }
}

fn appendShape(comptime tag: S.Tag, comptime T: type) void {
    switch (tag) {
        .raw_clock, .service_checkpoint, .runtime_readiness_checkpoint => @compileError("covered payload remains independently compared in compact"),
        .acceptance => exactFields(T, .{ "kind", "incoming", "cut", "deferred", "evidence", "returned_error", "effective_frame" }),
        .live_tick_event, .live_tick_input, .trace_batch, .actual_input, .actual_canonical_schedule, .receipt_poll, .actual_status_snapshot, .tick_return => exactFields(T, .{ "kind", "value" }),
        .frontier => exactFields(T, .{ "kind", "phase", "observed", "effective" }),
        .pcm_f32le_v1_bits => exactFields(T, .{ "kind", "nested_direct_render", "bits" }),
        .two_cut_real_visible_headroom => {
            exactFields(T, .{ "kind", "facts", "ready" });
            exactFields(@typeInfo(@FieldType(T, "facts")).array.child, .{ "index", "generation", "visible", "consumed", "stopped" });
        },
        .acceptance_hook => exactFields(T, .{ "kind", "stage", "index" }),
        .after_scan => exactFields(T, .{ "kind", "occurrence", "completed", "first_job", "first_ordinal", "state" }),
        .nested_render_begin => exactFields(T, .{ "kind", "frames", "channels" }),
        .nested_render_end, .host_end => exactFields(T, .{ "kind", "frame" }),
        .host_begin => exactFields(T, .{ "kind", "sequence", "operation", "argument", "frame" }),
        .start_return, .stop_return => exactFields(T, .{ "kind", "ticket" }),
        .worker_return => exactFields(T, .{ "kind", "worked" }),
    }
}

pub fn encode(comptime tag: S.Tag, value: anytype, bytes: []u8) ![]const u8 {
    comptime appendShape(tag, @TypeOf(value));
    var e: codec.Encoder = .{ .bytes = bytes };
    switch (tag) {
        .raw_clock, .service_checkpoint, .runtime_readiness_checkpoint => @compileError("covered payload must remain in compact stream"),
        .acceptance => try e.put(try A.Acceptance.fromAppend(value)),
        .live_tick_event => try e.put(try A.TickEvent.fromPublic(value.value)),
        .live_tick_input, .actual_input => try e.put(value.value),
        .actual_canonical_schedule => try e.put(value.value),
        .frontier => try e.put(Frontier{ .phase = phase(value.phase), .observed = value.observed, .effective = value.effective }),
        .pcm_f32le_v1_bits => try e.put(Pcm{ .nested_direct_render = value.nested_direct_render, .bits = value.bits }),
        .two_cut_real_visible_headroom => {
            var mapped: Headrooms = .{ .facts = undefined, .ready = value.ready };
            for (value.facts, 0..) |v, i| mapped.facts[i] = .{ .index = v.index, .generation = v.generation, .visible = v.visible, .consumed = v.consumed, .stopped = v.stopped };
            try e.put(mapped);
        },
        .acceptance_hook => {
            if (value.index >= C.service_job_slots) return error.ComparisonSlot;
            try e.put(Hook{ .stage = stage(value.stage), .index = try count16(value.index) });
        },
        .after_scan => {
            if (value.completed > C.service_job_slots) return error.ComparisonSlot;
            try e.put(AfterScan{ .occurrence = value.occurrence, .completed = try count16(value.completed), .first_job = value.first_job, .first_ordinal = value.first_ordinal, .state = runtimeState(value.state) });
        },
        .nested_render_begin => try e.put(RenderBegin{ .frames = value.frames, .channels = value.channels }),
        .nested_render_end, .host_end => try e.put(@as(u64, value.frame)),
        .trace_batch => try e.put(try V.TraceDrain.fromPublic(value.value)),
        .receipt_poll => try e.put(V.optionalReceipt(value.value)),
        .actual_status_snapshot => try e.put(V.Status.fromPublic(value.value)),
        .host_begin => try e.put(HostBegin{ .sequence = value.sequence, .operation = kind(value.operation), .argument = value.argument, .frame = value.frame }),
        .start_return, .stop_return => try e.put(V.Ticket.fromPublic(value.ticket)),
        .worker_return => try e.put(@as(bool, value.worked)),
        .tick_return => try e.put(try V.TickOutcome.fromPublic(value.value)),
    }
    return bytes[0..e.offset];
}

fn decode(comptime T: type, bytes: []const u8) !T {
    var d: codec.Decoder = .{ .bytes = bytes };
    const result = try d.get(T);
    try d.finish();
    return result;
}
pub fn validate(tag: S.Tag, bytes: []const u8) !void {
    switch (tag) {
        .raw_clock, .service_checkpoint, .runtime_readiness_checkpoint => return error.ComparisonCoveredPayload,
        .acceptance => try (try decode(A.Acceptance, bytes)).validate(),
        .live_tick_event => try (try decode(A.TickEvent, bytes)).validate(),
        .live_tick_input, .actual_input => try (try decode(trace.Input, bytes)).validate(),
        .actual_canonical_schedule => try (try decode(trace.ScheduleEntry, bytes)).validate(),
        .frontier => _ = try decode(Frontier, bytes),
        .pcm_f32le_v1_bits => _ = try decode(Pcm, bytes),
        .two_cut_real_visible_headroom => {
            const value = try decode(Headrooms, bytes);
            for (value.facts) |v| if (v.index >= C.service_stream_slots) return error.ComparisonSlot;
        },
        .acceptance_hook => {
            const value = try decode(Hook, bytes);
            if (value.index >= C.service_job_slots) return error.ComparisonSlot;
        },
        .after_scan => if ((try decode(AfterScan, bytes)).completed > C.service_job_slots) return error.ComparisonSlot,
        .nested_render_begin => {
            const v = try decode(RenderBegin, bytes);
            if (v.frames != 256 or v.channels != 2) return error.ComparisonRender;
        },
        .nested_render_end, .host_end => _ = try decode(u64, bytes),
        .trace_batch => _ = try decode(V.TraceDrain, bytes),
        .receipt_poll => _ = try decode(?V.Receipt, bytes),
        .actual_status_snapshot => _ = try decode(V.Status, bytes),
        .host_begin => _ = try decode(HostBegin, bytes),
        .start_return, .stop_return => _ = try decode(V.Ticket, bytes),
        .worker_return => _ = try decode(bool, bytes),
        .tick_return => _ = try decode(V.TickOutcome, bytes),
    }
}

pub fn summary(value: anytype) S.Summary {
    var clocks: @FieldType(S.Summary, "clocks") = undefined;
    for (value.clocks, 0..) |v, i| clocks[i] = .{
        .operation = v.operation,
        .stage = switch (v.stage) {
            .begin => .begin,
            .end => .end,
        },
        .job = v.job,
        .value = v.sample.value,
        .available = v.sample.available,
        .error_code = v.sample.error_code,
    };
    return .{
        .sequence = value.sequence,
        .kind = kind(value.kind),
        .argument = value.argument,
        .allow_cut = value.allow_cut,
        .cut_limit = value.cut_limit,
        .cut_count = value.cut_count,
        .cuts = value.cuts,
        .accepted_tick = value.accepted_tick,
        .accepted_frame_count = value.accepted_frame_count,
        .accepted_first_frame = value.accepted_first_frame,
        .accepted_last_frame = value.accepted_last_frame,
        .clock_count = value.clock_count,
        .clocks = clocks,
        .checkpoints = value.checkpoints,
        .after_scans = value.after_scans,
        .frame_before = value.frame_before,
        .frame_after = value.frame_after,
        .has_ticket = value.has_ticket,
        .ticket = V.Ticket.fromPublic(value.ticket),
    };
}
comptime {
    @setEvalBranchQuota(50_000);
    if (codec.maxSize(Pcm) != 2049 or codec.maxSize(Headrooms) != 109 or codec.maxSize(Hook) != 3 or
        codec.maxSize(AfterScan) != 27 or codec.maxSize(Frontier) != 17 or codec.maxSize(HostBegin) != 25)
        @compileError("comparison payload bound changed");
    for (.{ A.Acceptance, A.TickEvent, Pcm, Headrooms, Hook, AfterScan, Frontier, HostBegin, trace.Input, trace.ScheduleEntry, V.Status }) |T| {
        if (codec.maxSize(T) + 28 > 4096) @compileError("comparison record ceiling exceeded");
    }
}

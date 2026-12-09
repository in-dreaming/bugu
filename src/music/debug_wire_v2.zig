//! Major-2 local debugger protocol: complete StatusV1, no lossy defaults.
//! Legacy SMEDBG01 stays available only through the explicit V1 parser.
//! Length-delimited local debugger protocol. No native struct/usize/pointer dump.
//! Reuses the canonical typed trace codec; owned status has an explicit byte ABI.
const std = @import("std");
const music = @import("api.zig");
pub const observer = @import("runtime_observer.zig");
const trace = @import("sme-trace");
const codec = trace.codec;
const audio = @import("bugu_audio");
const bank_schema = @import("sme-bank").schema;
const registry = @import("sme-generation-admission").registry;

pub const major: u16 = 2;
pub const minor: u16 = 0;
pub const prefix_bytes: usize = 40;
pub const max_request_bytes: usize = prefix_bytes + 18;
pub const max_response_bytes: usize = prefix_bytes + 512 + observer.record_capacity * (17 + trace.schema.max_record_bytes);
pub const supported_sections: u64 = 7; // status, canonical inputs, canonical schedule
pub const Nonce = [16]u8;
pub const zero_nonce: Nonce = @splat(0);
pub const Kind = enum(u16) { hello = 1, poll = 2, bye = 3, welcome = 129, empty = 130, frame = 131, closed = 132, bye_ack = 133, frame_details = 134, rejected = 255 };
pub const Reject = enum(u16) { protocol_version = 1, observer_version = 2, trace_version = 3, capability = 4, message_size = 5, order = 6, nonce = 7, unsupported_request = 8 };
pub const Envelope = struct { kind: Kind, payload_bytes: u32, request_sequence: u64, nonce: Nonce };
pub const Hello = struct { protocol_minor: u16 = minor, observer_version: u16 = 1, trace_version: u16 = trace.schema.version, max_response_bytes: u32 = max_response_bytes, required_sections: u64 = supported_sections };
pub const Welcome = struct {
    protocol_minor: u16,
    observer_version: u16,
    trace_version: u16,
    max_response_bytes: u32,
    supported_sections: u64,
    subscription: observer.Handle,
    transport_dropped_frames: u64,
};
pub const DecodedFrame = struct { transport_dropped_frames: u64 };
pub const DecodedFooter = struct { footer: observer.Footer, transport_dropped_frames: u64 };

const status_extension_fields = .{ "resident_transaction_pending", "diagnostics_complete", "replay_unsupported", "trace_inputs_dropped", "trace_schedule_dropped", "trace_counter_exhausted", "stream_fault", "stream_fault_count", "stream_fault_details_dropped", "stream_fault_group_retirement_pending", "degraded", "rendering_segment", "source_incarnation", "source_switch", "source_switch_count", "source_switch_retirement_pending" };
const status_original_fields = .{ "version", "context", "kind", "state", "bank", "bank_content_hash", "committed_state", "committed_segment", "render_frame", "transport_epoch", "pending", "outstanding_sample_leases", "observation_sequence", "complete", "dropped_observations" };
fn extensionBytes() usize {
    var bytes: usize = 0;
    inline for (status_extension_fields) |name| bytes += codec.maxSize(@FieldType(music.MusicRuntimeStatusV1, name));
    return bytes;
}
comptime {
    @setEvalBranchQuota(40_000);
    for (std.meta.fields(music.MusicRuntimeStatusV1)) |field| {
        var found = false;
        for (status_original_fields ++ status_extension_fields) |name| {
            if (std.mem.eql(u8, field.name, name)) found = true;
        }
        if (!found) @compileError("Explicit debugger wire status field missing: " ++ field.name);
    }
}

// Fixed scalar status layout, including a present BankRefV1 and its explicit
// index/generation fields. Reserved fixed-header budget is checked at compile.
const max_status_bytes = 2 + 8 + 1 + 1 + codec.maxSize(?music.MusicBankRefV1) + 32 + 8 + 8 + 8 + 8 + 1 + 8 + 8 + 1 + 8 + extensionBytes();
const max_frame_header_bytes = 8 + 2 + codec.maxSize(observer.Handle) + 8 + 1 + 9 + max_status_bytes + 8 + 8 + 8 + 2 + 8 + codec.maxSize(observer.Loss) + 1;
comptime {
    @setEvalBranchQuota(40_000);
    if (max_frame_header_bytes > 512) @compileError("local observer header exceeds reserved byte budget");
    if (codec.maxSize(trace.Input) > trace.schema.max_record_bytes or codec.maxSize(trace.ScheduleEntry) > trace.schema.max_record_bytes)
        @compileError("observer trace extension exceeds the frozen local message bound");
}

pub fn encodeEnvelope(output: []u8, envelope: Envelope) !void {
    if (output.len < prefix_bytes) return error.BufferTooSmall;
    var encoder: codec.Encoder = .{ .bytes = output[0..prefix_bytes] };
    try encoder.put(@as([8]u8, "SMEDBG02".*));
    try encoder.put(major);
    try encoder.put(@intFromEnum(envelope.kind));
    try encoder.put(envelope.payload_bytes);
    try encoder.put(envelope.request_sequence);
    try encoder.put(envelope.nonce);
    std.debug.assert(encoder.offset == prefix_bytes);
}
pub fn decodeEnvelope(input: []const u8, max_total_bytes: usize) !Envelope {
    if (input.len != prefix_bytes) return error.InvalidLength;
    var decoder: codec.Decoder = .{ .bytes = input };
    const magic = try decoder.get([8]u8);
    if (std.mem.eql(u8, &magic, "SMEDBG01")) return error.ProtocolVersionMismatch;
    if (!std.mem.eql(u8, &magic, "SMEDBG02")) return error.InvalidMagic;
    if (try decoder.get(u16) != major) return error.ProtocolVersionMismatch;
    const kind = try decoder.get(Kind);
    const payload = try decoder.get(u32);
    if (max_total_bytes < prefix_bytes or payload > max_total_bytes - prefix_bytes) return error.MessageTooLarge;
    const sequence = try decoder.get(u64);
    if (sequence == 0) return error.InvalidOrder;
    const nonce = try decoder.get(Nonce);
    try decoder.finish();
    return .{ .kind = kind, .payload_bytes = payload, .request_sequence = sequence, .nonce = nonce };
}
pub fn encodeRequest(output: []u8, kind: Kind, sequence: u64, nonce: Nonce, hello: ?Hello) ![]const u8 {
    var encoder: codec.Encoder = .{ .bytes = if (output.len >= prefix_bytes) output[prefix_bytes..] else return error.BufferTooSmall };
    switch (kind) {
        .hello => try encoder.put(hello orelse return error.InvalidLength),
        .poll, .bye => if (hello != null) return error.InvalidLength,
        else => return error.UnsupportedRequest,
    }
    try encodeEnvelope(output, .{ .kind = kind, .payload_bytes = @intCast(encoder.offset), .request_sequence = sequence, .nonce = nonce });
    return output[0 .. prefix_bytes + encoder.offset];
}
pub fn decodeHello(payload: []const u8) !Hello {
    var decoder: codec.Decoder = .{ .bytes = payload };
    const value = try decoder.get(Hello);
    try decoder.finish();
    return value;
}
pub fn validateHello(value: Hello) ?Reject {
    if (value.protocol_minor != minor) return .protocol_version;
    if (value.observer_version != observer.version) return .observer_version;
    if (value.trace_version != trace.schema.version) return .trace_version;
    if (value.required_sections & ~supported_sections != 0) return .capability;
    if (value.max_response_bytes < max_response_bytes) return .message_size;
    return null;
}
pub fn encodeWelcome(output: []u8, value: Welcome) !usize {
    var encoder: codec.Encoder = .{ .bytes = output };
    try encoder.put(value);
    return encoder.offset;
}
pub fn decodeWelcome(input: []const u8) !Welcome {
    var decoder: codec.Decoder = .{ .bytes = input };
    const value = try decoder.get(Welcome);
    try decoder.finish();
    if (value.protocol_minor != minor) return error.ProtocolVersionMismatch;
    if (value.observer_version != observer.version) return error.SnapshotVersionMismatch;
    if (value.trace_version != trace.schema.version) return error.TraceVersionMismatch;
    if (value.max_response_bytes != max_response_bytes or value.supported_sections != supported_sections) return error.UnsupportedCapability;
    try validateHandle(value.subscription);
    return value;
}
fn validateHandle(value: observer.Handle) !void {
    if (value.context == 0 or value.storage_id == 0 or value.incarnation == 0) return error.StaleObserver;
}
fn putStatus(encoder: *codec.Encoder, status: music.MusicRuntimeStatusV1) !void {
    try encoder.put(status.version);
    try encoder.put(status.context);
    const kind: u8 = switch (status.kind) {
        .shipping_game => 0,
        .authoring => 1,
        .offline => 2,
        .debug => 3,
    };
    const state: u8 = switch (status.state) {
        .uninitialized => 0,
        .loading_bank => 1,
        .ready => 2,
        .starting => 3,
        .playing => 4,
        .paused => 5,
        .stopping => 6,
        .shutting_down => 7,
        .destroyed => 8,
    };
    try encoder.put(kind);
    try encoder.put(state);
    try encoder.put(status.bank);
    try encoder.put(status.bank_content_hash);
    try encoder.put(@intFromEnum(status.committed_state));
    try encoder.put(@intFromEnum(status.committed_segment));
    try encoder.put(status.render_frame);
    try encoder.put(status.transport_epoch);
    try encoder.put(status.pending);
    try encoder.put(status.outstanding_sample_leases);
    try encoder.put(status.observation_sequence);
    try encoder.put(status.complete);
    try encoder.put(status.dropped_observations);
    inline for (status_extension_fields) |name| try encoder.put(@field(status, name));
}
// Public identity IDs are non-exhaustive integer domains, unlike closed wire
// enum discriminants. Preserve those IDs while retaining strict enum/bool checks.
fn getStatusValue(comptime T: type, decoder: *codec.Decoder) codec.Error!T {
    return switch (@typeInfo(T)) {
        .@"enum" => |info| if (info.is_exhaustive) try decoder.get(T) else @enumFromInt(try decoder.get(info.tag_type)),
        .@"struct" => |info| blk: {
            var value: T = undefined;
            inline for (info.fields) |field| @field(value, field.name) = try getStatusValue(field.type, decoder);
            break :blk value;
        },
        .optional => |info| if (try decoder.get(bool)) try getStatusValue(info.child, decoder) else null,
        else => try decoder.get(T),
    };
}
fn getStatus(decoder: *codec.Decoder) !music.MusicRuntimeStatusV1 {
    const version = try decoder.get(u16);
    if (version != 1) return error.SnapshotVersionMismatch;
    const context = try decoder.get(u64);
    if (context == 0) return error.InvalidStatus;
    const kind: music.MusicContextKind = switch (try decoder.get(u8)) {
        0 => .shipping_game,
        1 => .authoring,
        2 => .offline,
        3 => .debug,
        else => return error.InvalidEnum,
    };
    const state: music.MusicRuntimeState = switch (try decoder.get(u8)) {
        0 => .uninitialized,
        1 => .loading_bank,
        2 => .ready,
        3 => .starting,
        4 => .playing,
        5 => .paused,
        6 => .stopping,
        7 => .shutting_down,
        8 => .destroyed,
        else => return error.InvalidEnum,
    };
    const bank = try decoder.get(?music.MusicBankRefV1);
    if (bank) |value| if (value.context != context or !value.handle.isValid() or value.asset_generation == 0) return error.InvalidStatus;
    var status: music.MusicRuntimeStatusV1 = .{ .version = version, .context = context, .kind = kind, .state = state, .bank = bank, .bank_content_hash = try decoder.get([32]u8), .committed_state = @enumFromInt(try decoder.get(u64)), .committed_segment = @enumFromInt(try decoder.get(u64)), .render_frame = try decoder.get(u64), .transport_epoch = try decoder.get(u64), .pending = try decoder.get(bool), .outstanding_sample_leases = try decoder.get(u64), .observation_sequence = try decoder.get(u64), .complete = try decoder.get(bool), .dropped_observations = try decoder.get(u64) };
    inline for (status_extension_fields) |name| @field(status, name) = try getStatusValue(@FieldType(music.MusicRuntimeStatusV1, name), decoder);
    return status;
}
pub fn encodeFrame(output: []u8, frame: *const observer.Frame, transport_drops: u64) !usize {
    const header = frame.header;
    if (header.record_count > observer.record_capacity or !std.meta.eql(header.sections, observer.Sections{})) return error.UnsupportedCapability;
    var encoder: codec.Encoder = .{ .bytes = output };
    try encoder.put(transport_drops);
    try encoder.put(header.version);
    try encoder.put(header.subscription);
    try encoder.put(header.sequence);
    try encoder.put(header.operation);
    try encoder.put(header.control_tick);
    try putStatus(&encoder, header.status);
    try encoder.put(supported_sections);
    try encoder.put(header.input_begin);
    try encoder.put(header.schedule_begin);
    try encoder.put(@as(u16, @intCast(header.record_count)));
    try encoder.put(header.offered_records);
    try encoder.put(header.loss);
    try encoder.put(header.canonical_history_incomplete);
    for (0..header.record_count) |i| {
        const row = frame.records[i] orelse return error.InvalidLength;
        try encoder.put(row.sequence);
        try encoder.put(row.source_ordinal);
        switch (row.fact) {
            .input => |fact| {
                try encoder.put(@as(u8, 1));
                try encoder.put(fact);
            },
            .schedule => |fact| {
                try encoder.put(@as(u8, 2));
                try encoder.put(fact);
            },
        }
    }
    return encoder.offset;
}
/// Decodes into a caller-owned scratch Frame. On failure it is partial and must
/// not replace a visible model. No maximal Frame by-value return or allocation.
pub fn decodeFrame(input: []const u8, output: *observer.Frame) !DecodedFrame {
    var decoder: codec.Decoder = .{ .bytes = input };
    const transport_drops = try decoder.get(u64);
    output.header.version = try decoder.get(u16);
    if (output.header.version != observer.version) return error.SnapshotVersionMismatch;
    output.header.owned_value_bytes = @sizeOf(observer.Frame); // Local ABI only.
    output.header.subscription = try decoder.get(observer.Handle);
    try validateHandle(output.header.subscription);
    output.header.sequence = try decoder.get(u64);
    output.header.operation = try decoder.get(observer.Operation);
    output.header.control_tick = try decoder.get(?u64);
    output.header.status = try getStatus(&decoder);
    if (output.header.status.context != output.header.subscription.context) return error.InvalidStatus;
    if (try decoder.get(u64) != supported_sections) return error.UnsupportedCapability;
    output.header.sections = .{};
    output.header.input_begin = try decoder.get(u64);
    output.header.schedule_begin = try decoder.get(u64);
    output.header.record_count = try decoder.get(u16);
    if (output.header.record_count > observer.record_capacity) return error.InvalidLength;
    output.header.offered_records = try decoder.get(u64);
    output.header.loss = try decoder.get(observer.Loss);
    output.header.canonical_history_incomplete = try decoder.get(bool);
    for (&output.records) |*row| row.* = null;
    var previous: u64 = 0;
    for (0..output.header.record_count) |i| {
        const sequence = try decoder.get(u64);
        if (sequence <= previous or sequence > output.header.offered_records) return error.InvalidOrder;
        previous = sequence;
        const ordinal = try decoder.get(u64);
        const fact: @FieldType(observer.Record, "fact") = switch (try decoder.get(u8)) {
            1 => .{ .input = try decoder.get(trace.Input) },
            2 => .{ .schedule = try decoder.get(trace.ScheduleEntry) },
            else => return error.InvalidEnum,
        };
        switch (fact) {
            .input => |value| {
                if (ordinal < output.header.input_begin) return error.InvalidOrder;
                try value.validate();
            },
            .schedule => |value| {
                if (ordinal < output.header.schedule_begin) return error.InvalidOrder;
                try value.validate();
            },
        }
        output.records[i] = .{ .sequence = sequence, .source_ordinal = ordinal, .fact = fact };
    }
    if (output.header.sequence == 0 or (output.header.operation == .control_tick) != (output.header.control_tick != null)) return error.InvalidOrder;
    try decoder.finish();
    return .{ .transport_dropped_frames = transport_drops };
}
pub fn encodeFooter(output: []u8, footer: observer.Footer, transport_drops: u64) !usize {
    var encoder: codec.Encoder = .{ .bytes = output };
    try encoder.put(transport_drops);
    try encoder.put(footer.version);
    try encoder.put(footer.subscription);
    try encoder.put(footer.reason);
    try encoder.put(footer.attempted_publications);
    try encoder.put(footer.offered_records);
    try putStatus(&encoder, footer.last_status);
    try encoder.put(footer.loss);
    try encoder.put(footer.canonical_history_incomplete);
    return encoder.offset;
}
pub fn decodeFooter(input: []const u8) !DecodedFooter {
    var decoder: codec.Decoder = .{ .bytes = input };
    const drops = try decoder.get(u64);
    const version = try decoder.get(u16);
    if (version != observer.version) return error.SnapshotVersionMismatch;
    const handle = try decoder.get(observer.Handle);
    try validateHandle(handle);
    const reason = try decoder.get(observer.CloseReason);
    const attempts = try decoder.get(u64);
    const offered = try decoder.get(u64);
    const status = try getStatus(&decoder);
    if (status.context != handle.context) return error.InvalidStatus;
    const loss = try decoder.get(observer.Loss);
    const incomplete = try decoder.get(bool);
    try decoder.finish();
    return .{ .transport_dropped_frames = drops, .footer = .{ .version = version, .subscription = handle, .reason = reason, .attempted_publications = attempts, .offered_records = offered, .last_status = status, .loss = loss, .canonical_history_incomplete = incomplete } };
}

pub const details = observer.details;
pub const details_capability: u64 = 8;
pub const selector_capability: u64 = 16;
pub const current_capability: u64 = 32;
pub const all_supported_sections: u64 = supported_sections | details_capability | selector_capability | current_capability;
pub const details_max_response_bytes: usize = prefix_bytes + 4 + (max_response_bytes - prefix_bytes) + codec.maxSize(details.Publication) + codec.maxSize(details.Details);
comptime {
    @setEvalBranchQuota(200_000);
    // These are the actual bounded catalogs sampled by the Control producer.
    if (details.group_capacity != audio.runtime.music_group.max_groups or
        details.layer_capacity != audio.runtime.music_group.max_layers or
        details.bus_capacity != audio.runtime.bus_runtime.bg.max_buses or
        details.stream_capacity != @import("sme-planner").max_bindings or
        details.generation_capacity != registry.capacity or
        details.selector_capacity != bank_schema.Limits.selection_selectors or
        details.selector_history_capacity != bank_schema.Limits.selector_history or
        details.current_target_capacity != audio.runtime.bus_runtime.debug_targets.capacity or
        details.layer_route_capacity != audio.runtime.bus_runtime.layer_lane_capacity) @compileError("details owner capacity drift");
    if (details_max_response_bytes > 512 * 1024) @compileError("details wire exceeds explicit 512 KiB message ceiling");
}
pub fn validateHelloWithDetails(value: Hello, available: bool) ?Reject {
    if (value.required_sections & details_capability == 0) return validateHello(value);
    if (!available or value.required_sections != all_supported_sections) return .capability;
    var base = value;
    base.required_sections = supported_sections;
    if (validateHello(base)) |reason| return reason;
    if (value.max_response_bytes < details_max_response_bytes) return .message_size;
    return null;
}
pub fn decodeWelcomeWithDetails(input: []const u8, requested: bool) !Welcome {
    if (!requested) return decodeWelcome(input);
    var decoder: codec.Decoder = .{ .bytes = input };
    const value = try decoder.get(Welcome);
    try decoder.finish();
    if (value.protocol_minor != minor or value.observer_version != observer.version or value.trace_version != trace.schema.version) return error.ProtocolVersionMismatch;
    if (value.supported_sections != all_supported_sections or value.max_response_bytes != details_max_response_bytes) return error.UnsupportedCapability;
    try validateHandle(value.subscription);
    return value;
}
fn validateSection(section: details.Section, rows: anytype) !void {
    if (section.count > rows.len or section.unavailable_count > rows.len or @as(u32, section.count) + section.unavailable_count > rows.len) return error.InvalidLength;
    if (section.availability == .unavailable and (section.count != 0 or section.unavailable_count != 0)) return error.InvalidDetails;
    if (section.availability == .available and section.unavailable_count != 0) return error.InvalidDetails;
    for (rows, 0..) |row, i| if ((row != null) != (i < section.count)) return error.InvalidLength;
}
pub fn validateDetailsPair(frame: *const observer.Frame, publication: details.Publication, value: ?*const details.Details) !void {
    if (publication.version != details.version) return error.SnapshotVersionMismatch;
    if (!std.meta.eql(publication.subscription, frame.header.subscription)) return error.StaleObserver;
    if (publication.sequence == 0 or publication.sequence != frame.header.sequence) return error.InvalidOrder;
    if (publication.sample_state != .sampled) {
        if (value != null) return error.InvalidDetails;
        return;
    }
    const snapshot = value orelse return error.InvalidDetails;
    if (snapshot.version != details.version or snapshot.context != publication.subscription.context or snapshot.fenced_snapshot) return error.InvalidDetails;
    if (std.enums.fromInt(music.MusicRuntimeState, snapshot.runtime_state) == null) return error.InvalidEnum;
    if (frame.header.control_tick) |tick| if (tick != snapshot.control_tick) return error.InvalidOrder;
    if (snapshot.transport) |transport| {
        if (transport.generation == 0 or transport.transport_epoch == 0 or transport.device_epoch == 0 or transport.frame != snapshot.sampled_render_frame or transport.meter_numerator == 0 or transport.meter_denominator == 0 or transport.tempo_end_tick <= transport.tempo_start_tick or transport.start_milli_bpm == 0 or transport.end_milli_bpm == 0 or std.enums.fromInt(bank_schema.TempoCurve, transport.curve) == null) return error.InvalidDetails;
    }
    try validateSection(snapshot.groups, &snapshot.group_values);
    try validateSection(snapshot.buses, &snapshot.bus_values);
    try validateSection(snapshot.streams, &snapshot.stream_values);
    try validateSection(snapshot.generations, &snapshot.generation_values);
    try validateSection(snapshot.selectors, &snapshot.selector_values);
    try validateSection(snapshot.current_targets, &snapshot.target_values);
    try validateSection(snapshot.layer_routes, &snapshot.layer_route_values);
    for (snapshot.group_values[0..snapshot.groups.count], 0..) |row, index| {
        const group = row.?;
        if (group.index >= details.group_capacity or group.incarnation == 0 or group.generation == 0 or group.layer_count > details.layer_capacity or std.enums.fromInt(audio.runtime.music_group.State, group.state) == null) return error.InvalidDetails;
        for (snapshot.group_values[0..index]) |prior| if (prior.?.index == group.index) return error.InvalidDetails;
        for (&group.layers, 0..) |layer, i| {
            if ((layer != null) != (i < group.layer_count)) return error.InvalidLength;
            if (layer) |value_layer| if (std.enums.fromInt(audio.runtime.virtual_voice.State, value_layer.state) == null) return error.InvalidEnum;
        }
    }
    for (snapshot.bus_values[0..snapshot.buses.count], 0..) |row, index| {
        const bus = row.?;
        if (bus.graph_index >= audio.runtime.bus_runtime.graph_capacity or bus.graph_incarnation == 0 or bus.runtime_generation == 0) return error.InvalidDetails;
        for (snapshot.bus_values[0..index]) |prior_row| {
            const prior = prior_row.?;
            if (prior.graph_index == bus.graph_index and prior.graph_incarnation == bus.graph_incarnation and prior.bus_id == bus.bus_id) return error.InvalidDetails;
        }
    }
    for (snapshot.stream_values[0..snapshot.streams.count], 0..) |row, index| {
        const stream = row.?;
        try stream.observation.validate();
        if (stream.observation.facts.context != snapshot.context) return error.InvalidDetails;
        // These are one cached ReadinessSnapshot, not a current Render fence.
        // Match the original collectOwned acceptance/order constraints.
        if (index > 0) {
            const prior = snapshot.stream_values[index - 1].?.position;
            if (stream.position.control_tick != prior.control_tick or stream.position.accepted_control_frame != prior.accepted_control_frame or !trace.schema.before(prior, stream.position)) return error.InvalidOrder;
        }
    }
    for (snapshot.target_values[0..snapshot.current_targets.count], 0..) |optional, index| {
        const row = optional.?;
        if (row.graph_context == 0 or row.graph_index >= audio.runtime.bus_runtime.graph_capacity or row.graph_incarnation == 0 or row.request_token < 3 or row.request_token & 1 == 0 or !activeDetailsGeneration(snapshot, row.runtime_generation)) return error.InvalidDetails;
        const raw: f32 = @bitCast(row.raw_current_bits);
        if (!std.math.isFinite(raw) or raw < 0) return error.InvalidDetails;
        switch (row.kind) {
            .send_gain => {
                if (row.destination_bus == null or row.destination_bus.? == row.source_bus or row.route_gain_bits == null or row.wet_bits != null) return error.InvalidDetails;
                const route: f32 = @bitCast(row.route_gain_bits.?);
                if (!std.math.isFinite(route) or route < 0 or route > 1) return error.InvalidDetails;
            },
            .lowpass_hz => {
                if (row.destination_bus != null or row.route_gain_bits != null or row.wet_bits == null or raw == 0) return error.InvalidDetails;
                const wet: f32 = @bitCast(row.wet_bits.?);
                if (!std.math.isFinite(wet) or wet < 0 or wet > 1) return error.InvalidDetails;
            },
        }
        if (snapshot.buses.availability == .available) {
            if (!detailsBus(snapshot, row.graph_index, row.graph_incarnation, row.source_bus)) return error.InvalidDetails;
            if (row.destination_bus) |destination| if (!detailsBus(snapshot, row.graph_index, row.graph_incarnation, destination)) return error.InvalidDetails;
        }
        for (snapshot.target_values[0..index]) |previous| {
            const prior = previous.?;
            if (prior.graph_context != row.graph_context or prior.graph_index != row.graph_index or prior.graph_incarnation != row.graph_incarnation or prior.runtime_generation != row.runtime_generation or prior.request_token != row.request_token or prior.frame != row.frame) return error.InvalidDetails;
            if (prior.kind == row.kind and prior.target_id == row.target_id) return error.InvalidDetails;
        }
    }
    for (snapshot.layer_route_values[0..snapshot.layer_routes.count], 0..) |optional, index| {
        const row = optional.?;
        if (row.graph_context == 0 or row.graph_index >= audio.runtime.bus_runtime.graph_capacity or row.graph_incarnation == 0 or row.route_index >= audio.runtime.bus_runtime.route_capacity or row.route_incarnation == 0 or !activeDetailsGeneration(snapshot, row.runtime_generation)) return error.InvalidDetails;
        const group = for (snapshot.group_values[0..snapshot.groups.count]) |candidate| {
            const value_group = candidate.?;
            if (value_group.index == row.group_index and value_group.incarnation == row.group_incarnation and value_group.source_incarnation == row.source_incarnation and value_group.generation == row.runtime_generation and value_group.graph_generation == row.graph_incarnation and value_group.frame == row.group_observed_frame and row.layer < value_group.layer_count) break value_group;
        } else null;
        if (group == null) return error.InvalidDetails;
        if (snapshot.buses.availability == .available and !detailsBus(snapshot, row.graph_index, row.graph_incarnation, row.bus_id)) return error.InvalidDetails;
        for (snapshot.layer_route_values[0..index]) |previous| {
            const prior = previous.?;
            if (prior.graph_context == row.graph_context and prior.graph_index == row.graph_index and prior.graph_incarnation == row.graph_incarnation and (prior.bus_id == row.bus_id or (prior.group_index == row.group_index and prior.group_incarnation == row.group_incarnation and prior.source_incarnation == row.source_incarnation and prior.layer == row.layer))) return error.InvalidDetails;
        }
    }
    for (snapshot.selector_values[0..snapshot.selectors.count], 0..) |optional, index| {
        const row = optional.?;
        const kind = std.enums.fromInt(bank_schema.SelectorKind, row.kind) orelse return error.InvalidEnum;
        if (row.stable_id == 0 or row.capacity > details.selector_history_capacity or row.candidate_count > bank_schema.Limits.selector_candidates or row.history_len > row.capacity or row.history_len > row.revision or row.revision > row.epoch or row.sequence_cursor > row.candidate_count or (kind != .sequence and row.sequence_cursor != 0) or (row.revision == 0 and row.sequence_cursor != 0) or row.generation == 0 or row.transport_epoch == 0 or row.control_tick != snapshot.control_tick) return error.InvalidDetails;
        for (snapshot.selector_values[0..index]) |prior| if (prior.?.stable_id == row.stable_id) return error.InvalidDetails;
        var active_generation = false;
        for (snapshot.generation_values[0..snapshot.generations.count]) |entry| if (entry.?.active and entry.?.generation == row.generation) {
            active_generation = true;
        };
        if (!active_generation) return error.InvalidDetails;
        if (snapshot.transport) |transport| if (row.generation != transport.generation or row.transport_epoch != transport.transport_epoch) return error.InvalidDetails;
        for (&row.history, 0..) |id, h| {
            if ((id != null) != (h < row.history_len)) return error.InvalidLength;
            if (id) |value_id| {
                if (value_id == 0) return error.InvalidDetails;
                if (kind == .shuffle) for (row.history[0..h]) |prior| if (prior.? == value_id) return error.InvalidDetails;
            }
        }
    }
    for (snapshot.generation_values[0..snapshot.generations.count], 0..) |row, index| {
        const generation = row.?;
        if (generation.index >= details.generation_capacity or generation.incarnation == 0 or generation.generation == 0 or generation.build_id == 0 or std.enums.fromInt(registry.Coverage, generation.coverage) == null) return error.InvalidDetails;
        for (snapshot.generation_values[0..index]) |prior| if (prior.?.index == generation.index) return error.InvalidDetails;
    }
}
fn activeDetailsGeneration(snapshot: *const details.Details, generation: u64) bool {
    if (generation == 0) return false;
    for (snapshot.generation_values[0..snapshot.generations.count]) |entry| if (entry.?.active and entry.?.generation == generation) return true;
    return false;
}
fn detailsBus(snapshot: *const details.Details, index: u16, incarnation: u64, bus_id: u32) bool {
    for (snapshot.bus_values[0..snapshot.buses.count]) |entry| if (entry.?.graph_index == index and entry.?.graph_incarnation == incarnation and entry.?.bus_id == bus_id) return true;
    return false;
}
fn putDetails(encoder: *codec.Encoder, value: *const details.Details) !void {
    inline for (std.meta.fields(details.Details)) |field| {
        if (@typeInfo(field.type) == .array) {
            for (&@field(value, field.name)) |row| try encoder.put(row);
        } else try encoder.put(@field(value, field.name));
    }
}
fn getDetails(decoder: *codec.Decoder, value: *details.Details) !void {
    // Each array element is bounded. Never decode a maximal Details by value on
    // the caller stack; scratch is heap-owned and never visible until admission.
    inline for (std.meta.fields(details.Details)) |field| {
        if (@typeInfo(field.type) == .array) {
            for (&@field(value, field.name)) |*row| row.* = try decoder.get(@typeInfo(field.type).array.child);
        } else @field(value, field.name) = try decoder.get(field.type);
    }
}
pub fn encodeFrameDetails(output: []u8, frame: *const observer.Frame, publication: details.Publication, snapshot: ?*const details.Details, drops: u64) !usize {
    try validateDetailsPair(frame, publication, snapshot);
    if (output.len < 4) return error.BufferTooSmall;
    const frame_size = try encodeFrame(output[4..], frame, drops);
    std.mem.writeInt(u32, output[0..4], @intCast(frame_size), .little);
    var encoder: codec.Encoder = .{ .bytes = output, .offset = 4 + frame_size };
    try encoder.put(publication);
    if (snapshot) |value| try putDetails(&encoder, value);
    return encoder.offset;
}
pub fn decodeFrameDetails(input: []const u8, frame: *observer.Frame, publication: *details.Publication, snapshot: *details.Details) !DecodedFrame {
    if (input.len < 4 or input.len > details_max_response_bytes - prefix_bytes) return error.InvalidLength;
    const size = std.mem.readInt(u32, input[0..4], .little);
    if (size > max_response_bytes - prefix_bytes or size > input.len - 4) return error.InvalidLength;
    const result = try decodeFrame(input[4..][0..size], frame);
    var decoder: codec.Decoder = .{ .bytes = input, .offset = 4 + size };
    publication.* = try decoder.get(details.Publication);
    // Reject old layouts before interpreting any snapshot bytes.
    if (publication.version != details.version) return error.SnapshotVersionMismatch;
    if (publication.sample_state == .sampled) try getDetails(&decoder, snapshot);
    try decoder.finish();
    try validateDetailsPair(frame, publication.*, if (publication.sample_state == .sampled) snapshot else null);
    return result;
}

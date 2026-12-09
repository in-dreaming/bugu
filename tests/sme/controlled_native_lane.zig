//! Output-only deferred native lane evidence for the private lifecycle fixture.
//! Drain a completed role under actual producer exclusion. Chunk position is
//! drain order, never a claim of global callback-time order or replay authority.
const std = @import("std");
const f = @import("sme-stream-reload-fixture");
const C = @import("controlled_packet.zig");
const CS = @import("controlled_comparison.zig");
const native = f.rt.capture_order;
pub const codec = C.codec;
pub const max_records = 128;
pub const Mapping = struct { role: C.Role, main: u64, call: u64, native_operation: u64 };
pub const Header = struct { mapping: Mapping, first_sequence: u64, first_ordinal: u64, count: u16 };
pub const Kind = enum(u8) { begin = 1, point = 2, end = 3 };
pub const Entry = union(Kind) {
    begin: void,
    point: struct { site: C.ServiceSite, edge: C.Edge, index: u64, generation: u64, value: ?u64 },
    end: struct { point_count: u64, result_code: u32 },
};
pub const header_bytes = codec.maxSize(Header);
pub const max_entry_bytes = codec.maxSize(Entry);
pub const max_payload = header_bytes + max_records * max_entry_bytes;
pub const Chunk = struct {
    header: Header,
    entries: [max_records]Entry = undefined,
    pub fn retained(self: *const Chunk) []const Entry {
        return self.entries[0..self.header.count];
    }
};

pub fn roleFromNative(role: native.Role) C.Role {
    return switch (role) {
        .control => .control,
        .render => .render,
        .worker => .worker,
    };
}
fn edgeFromNative(edge: native.Edge) C.Edge {
    return switch (edge) {
        .before => .before,
        .after => .after,
    };
}
/// Exact inverse of the source's reviewed Service.orderSite mapping. It also
/// includes the real Control Ring sites installed by semantic_span. Unrelated
/// runtime/scheduler sites fail closed instead of acquiring implied coverage.
fn siteFromNative(site: native.Site) !C.ServiceSite {
    return switch (site) {
        .service_availability_readiness_sequence_before => .availability_readiness_sequence_before,
        .service_availability_readiness_frame => .availability_readiness_frame,
        .service_availability_readiness_control_consumed => .availability_readiness_control_consumed,
        .service_availability_readiness_produced => .availability_readiness_produced,
        .service_availability_readiness_sequence_after => .availability_readiness_sequence_after,
        .service_availability_acceptance_sequence_before => .availability_acceptance_sequence_before,
        .service_availability_acceptance_frame => .availability_acceptance_frame,
        .service_availability_acceptance_control_consumed => .availability_acceptance_control_consumed,
        .service_availability_acceptance_produced => .availability_acceptance_produced,
        .service_availability_acceptance_sequence_after => .availability_acceptance_sequence_after,
        .ring_consumed => .stream_ring_consumed,
        .ring_produced => .stream_ring_produced,
        .produced_release => .stream_produced,
        .service_stream_observation_frame => .stream_observation_frame,
        .service_worker_claim => .worker_claim,
        .service_worker_scan => .worker_scan,
        .service_worker_running => .worker_running,
        .service_worker_completed => .worker_completed,
        .service_worker_idle => .worker_idle,
        .service_job_queued => .job_queued,
        .service_job_free => .job_free,
        .service_worker_cancel => .worker_cancel,
        .service_worker_stopped => .worker_stopped,
        .service_acceptance_scan => .acceptance_scan,
        .service_publication_release => .publication_release,
        .service_publication_frontier => .publication_frontier,
        .service_visibility_head => .visibility_head,
        .service_visibility_produced => .visibility_produced,
        .service_visibility_stopped => .visibility_stopped,
        .service_visibility_release => .visibility_release,
        .service_visibility_poll => .visibility_poll,
        .service_visibility_ack => .visibility_ack,
        .service_readiness_stopped_first => .readiness_stopped_first,
        .service_readiness_stopped_second => .readiness_stopped_second,
        .service_readiness_sequence => .readiness_sequence,
        .service_readiness_frame => .readiness_frame,
        .service_readiness_consumed => .readiness_consumed,
        .service_readiness_produced => .readiness_produced,
        .service_readiness_job => .readiness_job,
        .service_readiness_final_sequence => .readiness_final_sequence,
        .service_render_sequence_odd => .render_sequence_odd,
        .service_render_consumed => .render_consumed,
        .service_render_frame => .render_frame,
        .service_render_sequence_even => .render_sequence_even,
        .service_stream_close_claim => .stream_close_claim,
        .service_stream_close_pending => .stream_close_pending,
        .service_stream_close_idle => .stream_close_idle,
        .service_service_prepare_claim => .service_prepare_claim,
        .service_service_prepare_idle => .service_prepare_idle,
        .consumed_release => .stream_consumed_release,
        .service_stream_close_visibility => .stream_close_visibility,
        .service_stream_close_stopped => .stream_close_stopped,
        .service_worker_release_progress => .worker_release_progress,
        .service_control_release_progress => .control_release_progress,
        .service_slot_guard_open => .slot_guard_open,
        .service_slot_guard_close => .slot_guard_close,
        .service_slot_guard_render_claim => .slot_guard_render_claim,
        .service_slot_guard_render_release => .slot_guard_render_release,
        .service_initial_entry_consumed => .initial_entry_consumed,
        .service_initial_entry_cancel => .initial_entry_cancel,
        else => error.NativeLaneSite,
    };
}
fn validMapping(mapping: Mapping) !void {
    if (mapping.main == 0 or mapping.main > C.max_calls or mapping.call == 0 or mapping.call > C.max_calls or
        mapping.native_operation == 0 or mapping.native_operation > C.max_calls) return error.NativeLaneMapping;
}
fn entryFromNative(record: native.Record) !Entry {
    if (record.sequence == 0 or record.operation == 0 or record.point_ordinal == 0) return error.NativeLaneCoordinate;
    return switch (record.kind) {
        .begin => blk: {
            if (record.point_ordinal != 1 or record.site != null or record.edge != .before or record.index != 0 or
                record.generation != 0 or record.value != null or record.point_count != 0 or record.result_code != 0)
                return error.NativeLaneCanonical;
            break :blk .begin;
        },
        .point => blk: {
            if (record.point_ordinal <= 1 or record.point_count != 0 or record.result_code != 0) return error.NativeLaneCanonical;
            break :blk .{ .point = .{ .site = try siteFromNative(record.site orelse return error.NativeLaneCanonical), .edge = edgeFromNative(record.edge), .index = record.index, .generation = record.generation, .value = record.value } };
        },
        .end => blk: {
            if (record.point_ordinal <= 1 or record.point_count != record.point_ordinal or record.site != null or
                record.edge != .after or record.index != 0 or record.generation != 0 or record.value != null)
                return error.NativeLaneCanonical;
            break :blk .{ .end = .{ .point_count = record.point_count, .result_code = record.result_code } };
        },
    };
}
fn validEntry(entry: Entry, ordinal: u64) !void {
    switch (entry) {
        .begin => if (ordinal != 1) return error.NativeLaneCanonical,
        .point => if (ordinal <= 1) return error.NativeLaneCanonical,
        .end => |value| if (ordinal <= 1 or value.point_count != ordinal) return error.NativeLaneCanonical,
    }
}
fn validHeader(header: Header) !void {
    try validMapping(header.mapping);
    if (header.count == 0 or header.count > max_records or header.first_sequence == 0 or header.first_ordinal == 0)
        return error.NativeLaneCoordinate;
    _ = std.math.add(u64, header.first_sequence, header.count - 1) catch return error.NativeLaneOverflow;
    _ = std.math.add(u64, header.first_ordinal, header.count - 1) catch return error.NativeLaneOverflow;
}

/// Does not consume a collector or allocate. Caller owns pop/exclusion and
/// the enclosing shared comparison-block accounting.
pub fn encode(mapping: Mapping, records: []const native.Record, output: []u8) ![]const u8 {
    try validMapping(mapping);
    if (records.len == 0 or records.len > max_records) return error.NativeLaneCount;
    const header: Header = .{ .mapping = mapping, .first_sequence = records[0].sequence, .first_ordinal = records[0].point_ordinal, .count = @intCast(records.len) };
    try validHeader(header);
    var encoder: codec.Encoder = .{ .bytes = output };
    try encoder.put(header);
    for (records, 0..) |record, index| {
        if (roleFromNative(record.role) != mapping.role or record.operation != mapping.native_operation)
            return error.NativeLaneMapping;
        if (record.sequence != header.first_sequence + index or record.point_ordinal != header.first_ordinal + index)
            return error.NativeLaneCoordinate;
        try encoder.put(try entryFromNative(record));
    }
    if (encoder.offset > max_payload) return error.NativeLaneCount;
    return output[0..encoder.offset];
}
pub fn decode(bytes: []const u8) !Chunk {
    if (bytes.len < header_bytes + 1 or bytes.len > max_payload) return error.NativeLaneCount;
    var decoder: codec.Decoder = .{ .bytes = bytes };
    const header = try decoder.get(Header);
    try validHeader(header);
    var chunk: Chunk = .{ .header = header };
    for (chunk.entries[0..header.count], 0..) |*entry, index| {
        entry.* = try decoder.get(Entry);
        try validEntry(entry.*, header.first_ordinal + index);
    }
    try decoder.finish();
    return chunk;
}

/// One complete native operation, possibly split over several drain chunks.
/// The caller carries last_sequence independently for each native lane. These
/// coordinates are unrelated to the compact expanded-checkpoint sequence.
pub const LaneState = struct { operation: u64 = 0, sequence: u64 = 0 };
pub const Operation = struct {
    mapping: Mapping,
    last_sequence: u64,
    last_ordinal: u64 = 0,
    began: bool = false,
    ended: bool = false,
    result_code: ?u32 = null,
    pub fn init(mapping: Mapping, previous: LaneState) !Operation {
        try validMapping(mapping);
        if (previous.sequence == std.math.maxInt(u64) or previous.operation == std.math.maxInt(u64)) return error.NativeLaneOverflow;
        if (mapping.native_operation != previous.operation + 1) return error.NativeLaneMapping;
        return .{ .mapping = mapping, .last_sequence = previous.sequence };
    }
    pub fn accept(self: *Operation, chunk: *const Chunk) !void {
        try validHeader(chunk.header);
        if (self.ended or !std.meta.eql(chunk.header.mapping, self.mapping)) return error.NativeLaneMapping;
        const sequence = std.math.add(u64, self.last_sequence, 1) catch return error.NativeLaneOverflow;
        const ordinal = std.math.add(u64, self.last_ordinal, 1) catch return error.NativeLaneOverflow;
        if (chunk.header.first_sequence != sequence or chunk.header.first_ordinal != ordinal) return error.NativeLaneCoordinate;
        var next = self.*;
        for (chunk.retained(), 0..) |entry, index| {
            const actual_ordinal = ordinal + index;
            try validEntry(entry, actual_ordinal);
            if (next.ended) return error.NativeLaneCanonical;
            switch (entry) {
                .begin => {
                    if (next.began or index != 0 or next.last_ordinal != 0) return error.NativeLaneCanonical;
                    next.began = true;
                },
                .point => if (!next.began) return error.NativeLaneCanonical,
                .end => |value| {
                    if (!next.began) return error.NativeLaneCanonical;
                    next.ended = true;
                    next.result_code = value.result_code;
                },
            }
            next.last_sequence = sequence + index;
            next.last_ordinal = actual_ordinal;
        }
        self.* = next;
    }
    pub fn finish(self: *const Operation) !LaneState {
        if (!self.began or !self.ended or self.result_code == null) return error.NativeLaneIncomplete;
        return .{ .operation = self.mapping.native_operation, .sequence = self.last_sequence };
    }
};

fn exactFields(comptime Actual: type, comptime Expected: type) void {
    const actual = std.meta.fields(Actual);
    const expected = std.meta.fields(Expected);
    if (actual.len != expected.len) @compileError("native lane field inventory changed");
    for (actual, expected) |x, y| if (!std.mem.eql(u8, x.name, y.name) or x.type != y.type)
        @compileError("native lane field/type changed");
}
fn enumNames(comptime Actual: type, comptime Expected: type) void {
    const actual = std.meta.fields(Actual);
    const expected = std.meta.fields(Expected);
    if (actual.len != expected.len) @compileError("native lane enum inventory changed");
    for (actual, expected) |x, y| if (!std.mem.eql(u8, x.name, y.name))
        @compileError("native lane enum member changed");
}
comptime {
    @setEvalBranchQuota(50_000);
    exactFields(native.Record, struct { role: native.Role, sequence: u64, operation: u64, point_ordinal: u64, kind: native.Kind, site: ?native.Site, edge: native.Edge, index: u64, generation: u64, value: ?u64, point_count: u64, result_code: u32 });
    enumNames(native.Role, enum(u8) { control, render, worker });
    enumNames(native.Kind, enum(u8) { begin, point, end });
    enumNames(native.Edge, enum(u8) { before, after });
    if (@typeInfo(native.Role).@"enum".tag_type != u8 or @typeInfo(native.Kind).@"enum".tag_type != u8 or
        @typeInfo(native.Edge).@"enum".tag_type != u8 or @typeInfo(native.Site).@"enum".tag_type != u8)
        @compileError("native lane enum width changed");
    if (std.meta.fields(C.ServiceSite).len != 60) @compileError("native Service site mapping needs review");
    if (header_bytes != 43 or max_entry_bytes != 28 or max_payload != 3627 or max_payload + CS.record_prefix > CS.max_record)
        @compileError("native lane chunk exceeds existing comparison record budget");
}

fn sampleRecords() [4]native.Record {
    return .{
        .{ .role = .worker, .sequence = 1, .operation = 1, .point_ordinal = 1, .kind = .begin, .edge = .before },
        .{ .role = .worker, .sequence = 2, .operation = 1, .point_ordinal = 2, .kind = .point, .site = .service_worker_scan, .edge = .before, .index = 47 },
        .{ .role = .worker, .sequence = 3, .operation = 1, .point_ordinal = 3, .kind = .point, .site = .service_worker_scan, .edge = .after, .index = 47, .value = 0 },
        .{ .role = .worker, .sequence = 4, .operation = 1, .point_ordinal = 4, .kind = .end, .edge = .after, .point_count = 4, .result_code = 1 },
    };
}
fn sampleMapping() Mapping {
    return .{ .role = .worker, .main = 7, .call = 13, .native_operation = 1 };
}

test "native lane chunks retain actual role mapping nulls and complete end" {
    const t = std.testing;
    try t.expectEqual(C.Role.worker, roleFromNative(.worker));
    try t.expectEqual(C.Role.render, roleFromNative(.render));
    try t.expectEqual(@as(u8, 1), @intFromEnum(roleFromNative(.worker)));
    try t.expectEqual(@as(u8, 2), @intFromEnum(roleFromNative(.render)));
    const records = sampleRecords();
    var bytes: [max_payload]u8 = undefined;
    const encoded = try encode(sampleMapping(), &records, &bytes);
    const chunk = try decode(encoded);
    try t.expectEqualDeep(sampleMapping(), chunk.header.mapping);
    try t.expectEqual(@as(u16, 4), chunk.header.count);
    try t.expect(chunk.entries[1].point.value == null);
    try t.expectEqual(@as(?u64, 0), chunk.entries[2].point.value);
    try t.expectEqual(@as(u32, 1), chunk.entries[3].end.result_code);
    var operation = try Operation.init(sampleMapping(), .{});
    try operation.accept(&chunk);
    try t.expectEqualDeep(LaneState{ .operation = 1, .sequence = 4 }, try operation.finish());
    try t.expectError(error.NativeLaneMapping, operation.accept(&chunk));
    var next_mapping = sampleMapping();
    next_mapping.native_operation = 2;
    _ = try Operation.init(next_mapping, try operation.finish());
    try t.expectError(error.NativeLaneMapping, Operation.init(sampleMapping(), try operation.finish()));
}

test "native lane chunk split preserves contiguous sequence and rejects missing or reordered seals" {
    const t = std.testing;
    const records = sampleRecords();
    var first_bytes: [max_payload]u8 = undefined;
    var second_bytes: [max_payload]u8 = undefined;
    const first = try decode(try encode(sampleMapping(), records[0..2], &first_bytes));
    var second = try decode(try encode(sampleMapping(), records[2..4], &second_bytes));
    var operation = try Operation.init(sampleMapping(), .{});
    try t.expectError(error.NativeLaneCoordinate, operation.accept(&second));
    try operation.accept(&first);
    try t.expectError(error.NativeLaneIncomplete, operation.finish());
    const saved = operation;
    second.header.first_sequence += 1;
    try t.expectError(error.NativeLaneCoordinate, operation.accept(&second));
    try t.expectEqualDeep(saved, operation);
    second.header.first_sequence -= 1;
    second.header.first_ordinal += 1;
    try t.expectError(error.NativeLaneCoordinate, operation.accept(&second));
    second.header.first_ordinal -= 1;
    second.entries[1].end.point_count = 5;
    try t.expectError(error.NativeLaneCanonical, operation.accept(&second));
    second.entries[1].end.point_count = 4;
    try operation.accept(&second);
    _ = try operation.finish();
}

test "native lane encoding rejects noncanonical native fields and unmapped sites" {
    const t = std.testing;
    var records = sampleRecords();
    var bytes: [max_payload]u8 = undefined;
    records[0].value = 0;
    try t.expectError(error.NativeLaneCanonical, encode(sampleMapping(), &records, &bytes));
    records = sampleRecords();
    records[1].point_count = 1;
    try t.expectError(error.NativeLaneCanonical, encode(sampleMapping(), &records, &bytes));
    records = sampleRecords();
    records[1].site = .runtime_collection_frame;
    try t.expectError(error.NativeLaneSite, encode(sampleMapping(), &records, &bytes));
    records = sampleRecords();
    records[2].role = .render;
    try t.expectError(error.NativeLaneMapping, encode(sampleMapping(), &records, &bytes));
    records = sampleRecords();
    records[2].sequence += 1;
    try t.expectError(error.NativeLaneCoordinate, encode(sampleMapping(), &records, &bytes));
    records = sampleRecords();
    records[3].edge = .before;
    try t.expectError(error.NativeLaneCanonical, encode(sampleMapping(), &records, &bytes));
    records = sampleRecords();
    records[0].sequence = std.math.maxInt(u64);
    try t.expectError(error.NativeLaneOverflow, encode(sampleMapping(), &records, &bytes));
    try t.expectError(error.NativeLaneCount, encode(sampleMapping(), &.{}, &bytes));
}

test "native lane fixed maxima and malformed bytes fail closed" {
    const t = std.testing;
    var records: [max_records]native.Record = undefined;
    for (&records, 0..) |*record, index| record.* = .{ .role = .control, .sequence = 100 + index, .operation = 1, .point_ordinal = 2 + index, .kind = .point, .site = .ring_consumed, .edge = .after, .index = 31, .generation = 37, .value = std.math.maxInt(u64) };
    var mapping = sampleMapping();
    mapping.role = .control;
    var bytes: [max_payload + 1]u8 = undefined;
    const encoded = try encode(mapping, &records, &bytes);
    try t.expectEqual(@as(usize, 3627), encoded.len);
    const chunk = try decode(encoded);
    try t.expectEqual(@as(u16, 128), chunk.header.count);
    bytes[encoded.len] = 0;
    try t.expectError(error.NativeLaneCount, decode(bytes[0 .. encoded.len + 1]));
    try t.expectError(error.Truncated, decode(encoded[0 .. encoded.len - 1]));
    bytes[header_bytes] = 0; // invalid Entry tag
    try t.expectError(error.InvalidEnum, decode(encoded));
    _ = try encode(mapping, &records, &bytes);
    bytes[header_bytes + 1] = 0; // invalid explicit ServiceSite
    try t.expectError(error.InvalidEnum, decode(encoded));
    _ = try encode(mapping, &records, &bytes);
    bytes[header_bytes + 1 + 1 + 1 + 8 + 8] = 2; // invalid optional presence
    try t.expectError(error.InvalidBoolean, decode(encoded));
    try t.expectError(error.BufferTooSmall, encode(mapping, &records, bytes[0..1]));
    try t.expectError(error.NativeLaneOverflow, Operation.init(sampleMapping(), .{ .sequence = std.math.maxInt(u64) }));
}

test "native lane preserves real initial-entry event identities in private packets" {
    const t = std.testing;
    var mapping = sampleMapping();
    mapping.role = .control;
    for ([_]native.Site{ .service_initial_entry_consumed, .service_initial_entry_cancel }, 0..) |site, index| {
        const record: native.Record = .{ .role = .control, .sequence = 1, .operation = mapping.native_operation, .point_ordinal = 2, .kind = .point, .site = site, .edge = .after, .index = 3, .generation = 4, .value = 5 };
        var bytes: [max_payload]u8 = undefined;
        const encoded = try encode(mapping, &.{record}, &bytes);
        const decoded = try decode(encoded);
        try t.expectEqual(@as(u8, @intCast(59 + index)), @intFromEnum(decoded.entries[0].point.site));
        try t.expectEqual(@as(?u64, 5), decoded.entries[0].point.value);
    }
}

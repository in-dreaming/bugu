//! Read-only admission of EXISTING TASK004 canonical recording bytes.
//! This is an offline, non-real-time owned-copy boundary, not a live endpoint,
//! RuntimeObserverV1, snapshot wire schema, or replay execution engine.
const std = @import("std");
const music = @import("music");
pub const trace = music.trace;
const s = trace.schema;

/// All limits are explicit caller budgets, in bytes or record counts. There are
/// no hidden production-profile defaults. Retained bytes count both decoded
/// arrays, excluding caller input buffers, allocator metadata and this struct.
pub const Limits = struct {
    max_encoded_bytes: usize,
    max_retained_bytes: usize,
    max_inputs: u32,
    max_schedule_entries: u32,

    pub fn validate(self: Limits) !void {
        if (self.max_encoded_bytes == 0 or self.max_retained_bytes == 0 or
            self.max_inputs > s.max_events or self.max_schedule_entries > s.max_events)
            return error.InvalidCapacity;
    }
};

/// Recursively reject a future pointer-bearing extension instead of silently
/// retaining borrowed runtime memory when a trace/status type grows.
pub fn requireOwnedValue(comptime T: type) void {
    switch (@typeInfo(T)) {
        .int, .bool, .@"enum", .void => {},
        .array => |v| requireOwnedValue(v.child),
        .optional => |v| requireOwnedValue(v.child),
        .@"struct" => |v| inline for (v.fields) |field| requireOwnedValue(field.type),
        .@"union" => |v| {
            if (v.tag_type == null) @compileError("observation must use a tagged union");
            inline for (v.fields) |field| requireOwnedValue(field.type);
        },
        else => @compileError("debug observation requires pointer-free numeric values"),
    }
}
comptime {
    @setEvalBranchQuota(20_000);
    requireOwnedValue(trace.Header);
    requireOwnedValue(trace.Input);
    requireOwnedValue(trace.ScheduleEntry);
    requireOwnedValue(music.MusicRuntimeStatusV1);
}

const Prefix = struct { header: trace.Header, count: u32 };
fn prefix(comptime T: type, bytes: []const u8, limit: u32) !Prefix {
    var decoder: trace.codec.Decoder = .{ .bytes = bytes };
    const magic = try decoder.get([8]u8);
    const expected = if (T == trace.Input) trace.replay_magic else trace.schedule_magic;
    if (!std.mem.eql(u8, &magic, &expected)) return error.InvalidMagic;
    const header = try decoder.get(trace.Header);
    try header.validate();
    const count = try decoder.get(u32);
    if (count > limit) return error.RecordLimitExceeded;
    if (count > (bytes.len - decoder.offset) / 2) return error.InvalidLength;
    return .{ .header = header, .count = count };
}

/// Unique ownership: do not copy this container; deinit once. All exposed rows
/// are returned by value, and no method accepts a runtime or renderer pointer.
pub const Recording = struct {
    input_recording: trace.Decoded(trace.Input),
    schedule_recording: trace.Decoded(trace.ScheduleEntry),

    pub fn open(allocator: std.mem.Allocator, input_bytes: []const u8, schedule_bytes: []const u8, limits: Limits) !Recording {
        try limits.validate();
        // Subtraction avoids overflow when summing hostile lengths.
        if (input_bytes.len > limits.max_encoded_bytes or
            schedule_bytes.len > limits.max_encoded_bytes - input_bytes.len)
            return error.MessageTooLarge;
        const inputs = try prefix(trace.Input, input_bytes, limits.max_inputs);
        const schedule = try prefix(trace.ScheduleEntry, schedule_bytes, limits.max_schedule_entries);
        try inputs.header.requireCompatible(schedule.header);
        // Bound both allocations before either is attempted. u64 is sufficient:
        // counts are at most schema.max_events and each value is <=512 bytes.
        const retained = @as(u64, inputs.count) * @sizeOf(trace.Input) +
            @as(u64, schedule.count) * @sizeOf(trace.ScheduleEntry);
        if (retained > limits.max_retained_bytes) return error.RetainedLimitExceeded;
        var owned_inputs = try trace.decode(trace.Input, allocator, input_bytes, limits.max_inputs);
        errdefer owned_inputs.deinit();
        const owned_schedule = try trace.decode(trace.ScheduleEntry, allocator, schedule_bytes, limits.max_schedule_entries);
        return .{ .input_recording = owned_inputs, .schedule_recording = owned_schedule };
    }

    pub fn deinit(self: *Recording) void {
        self.input_recording.deinit();
        self.schedule_recording.deinit();
        self.* = undefined;
    }

    pub fn header(self: *const Recording) trace.Header {
        return self.input_recording.header;
    }

    pub fn inputCount(self: *const Recording) usize {
        return self.input_recording.records.len;
    }

    pub fn scheduleCount(self: *const Recording) usize {
        return self.schedule_recording.records.len;
    }

    pub fn inputAt(self: *const Recording, index: usize) ?trace.Input {
        if (index >= self.inputCount()) return null;
        return self.input_recording.records[index];
    }

    pub fn scheduleAt(self: *const Recording, index: usize) ?trace.ScheduleEntry {
        if (index >= self.scheduleCount()) return null;
        return self.schedule_recording.records[index];
    }
};

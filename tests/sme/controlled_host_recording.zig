//! Private actual Host corpus, consumed only by the same finite test consumer.
//! Producers copy owned native values only. Serialization and I/O run on the
//! single non-RT consumer. This first gate records available families and is
//! explicitly incomplete: no plan/fresh/publication admission is exported.
const std = @import("std");
const live = @import("sme-author-live-owner");
const f = @import("sme-stream-reload-fixture");
const C = live.TestCapture;
const rt = live.audio.runtime;
const native = C.order;
const stream = rt.streaming.stream;
const readiness = stream.readiness_observation;
const witness = rt.readiness_witness;
const scheduler = rt.scheduler;
const trace = f.music.trace;
const codec = trace.codec;
const Sha = std.crypto.hash.sha2.Sha256;
const t = std.testing;
pub const publication_enabled = false;
pub const file_limit: u64 = 512 * 1024 * 1024;
pub const bank_limit: u64 = 32 * 1024 * 1024;
pub const queue_bytes = 4 * 1024 * 1024;
pub const queue_records = 16_384;
pub const max_payload = 64 * 1024;
pub const output_batch_bytes = 64 * 1024;
pub const max_callbacks = 4096;
pub const max_frames = 262_144;
pub const max_calls = 32_768;
pub const max_native_records = 16_000_000;
pub const max_wire_frames = 1_000_000;
pub const Role = enum(u8) { control = 0, worker = 1, render = 2 };
pub fn wireRole(role: native.Role) Role {
    return switch (role) {
        .control => .control,
        .worker => .worker,
        .render => .render,
    };
}
pub fn nativeRole(role: Role) native.Role {
    return switch (role) {
        .control => .control,
        .worker => .worker,
        .render => .render,
    };
}
pub const Family = enum(u16) {
    control_event = 1,
    worker_event = 2,
    render_event = 3,
    birth = 4,
    worker_fact = 5,
    raw_clock = 6,
    query = 7,
    supply = 8,
    throughput = 9,
    lifecycle = 10,
    acquisition = 11,
    reconciliation = 12,
    invalidation = 13,
    scheduler_control = 14,
    publication = 15,
    progress = 16,
    terminal = 17,
    source_final = 18,
    admission = 19,
    acceptance = 20,
    tick_event = 21,
    frontier = 22,
    input = 23,
    acceptance_hook = 24,
    readiness_checkpoint = 25,
    submitted_pcm = 26,
    discarded_pcm = 27,
    render_fact = 28,
    span_begin = 29,
    span_end = 30,
};
pub const Clock = struct { stage: stream.WorkerClockStage, job: u64, sample: stream.OfflineClockSample };
pub const Query = struct { key: readiness.QueryKey, read: readiness.QueryRead, returned: ?trace.Input };
pub const Supply = struct { handle: readiness.Handle, requested: ?u64, parent: u64, read: readiness.SupplyRead, attempt: u64 };
pub const Reconciliation = struct { read: witness.Reconciliation, attempt: u64 };
pub const Lifecycle = struct { read: readiness.LifecycleRead, attempt: u64 };
pub const Acceptance = struct { attempt: stream.LiveAcceptanceAttemptV1, effective_frame: u64 };
pub const Frontier = struct { phase: rt.ControlRuntime.TickPhaseV1, observed: u64, effective: u64 };
pub const Hook = struct { stage: stream.AcceptanceStage, index: usize };
pub const Pcm = struct { epoch: u64, first_frame: u64, channels: u16, samples: u32 };
pub fn Payload(comptime family: Family) type {
    return switch (family) {
        .control_event => C.ControlEvent,
        .worker_event => C.WorkerEvent,
        .render_event => C.RenderEvent,
        .birth => C.Binding.ServiceBirth,
        .worker_fact => stream.WorkerFact,
        .raw_clock => Clock,
        .query => Query,
        .supply => Supply,
        .throughput => readiness.ThroughputFold,
        .lifecycle => Lifecycle,
        .acquisition => witness.Acquisition,
        .reconciliation => Reconciliation,
        .invalidation => scheduler.render_observation.InvalidationPublication,
        .scheduler_control => scheduler.ControlObservation,
        .publication => scheduler.CausalPublication,
        .progress => scheduler.CausalProgress,
        .terminal => rt.music_group.Terminal,
        .source_final => rt.GroupSourceFinal,
        .admission => rt.RuntimeRenderer.TestRenderAdmission,
        .acceptance => Acceptance,
        .tick_event => rt.ControlRuntime.LiveTickEventV1,
        .frontier => Frontier,
        .input => trace.Input,
        .acceptance_hook => Hook,
        .readiness_checkpoint => rt.CausalReplayPoint,
        .submitted_pcm, .discarded_pcm => Pcm,
        .render_fact => rt.owned_render_facts.Event,
        .span_begin => rt.owned_render_facts.SpanBegin,
        .span_end => rt.owned_render_facts.SpanEnd,
    };
}
fn roleFor(family: Family) Role {
    return switch (family) {
        .worker_event, .birth, .worker_fact, .raw_clock => .worker,
        .render_event, .progress, .terminal, .admission, .submitted_pcm, .discarded_pcm, .render_fact, .span_begin, .span_end => .render,
        else => .control,
    };
}
pub const Failure = enum(u8) { none, queue_full, payload_bound, ordinal_overflow, borrowed_payload, role, io, codec, native_poison, grammar, corpus_bound };
pub const Descriptor = struct {
    byte_start: u64,
    ordinal: u64,
    operation: u64,
    length: u32,
    family: Family,
    reserved: u16 = 0,
};
comptime {
    if (@sizeOf(Descriptor) != 32) @compileError("Host descriptor bound changed");
}
/// One role producer and one UI consumer. Render ownership transfers only after
/// the actual callback join to Control's genuine shutdown Render operations.
pub const Lane = struct {
    role: Role = .control,
    bytes: [queue_bytes]u8 = undefined,
    descriptors: [queue_records]Descriptor = undefined,
    published: std.atomic.Value(u64) = .init(0),
    consumed: std.atomic.Value(u64) = .init(0),
    bytes_consumed: std.atomic.Value(u64) = .init(0),
    failure: std.atomic.Value(Failure) = .init(.none),
    // Producer-owned only. Never read concurrently by another actor.
    byte_tail: u64 = 0,
    ordinal: u64 = 0,
    attempted: u64 = 0,
    peak_bytes: u64 = 0,
    peak_records: u64 = 0,
    // Consumer-owned only.
    read_ordinal: u64 = 0,
    read_bytes: u64 = 0,
    pub fn fail(self: *Lane, why: Failure) void {
        _ = self.failure.cmpxchgStrong(.none, why, .monotonic, .monotonic);
    }
    pub fn push(self: *Lane, comptime family: Family, operation: u64, value: Payload(family)) void {
        if (comptime family == .submitted_pcm or family == .discarded_pcm) @compileError("PCM requires an owned sample copy");
        if (self.role != roleFor(family)) {
            self.fail(.role);
            return;
        }
        // Config bindings are supported only when empty. No borrowed payload
        // survives callback return; PCM takes its separate exact-copy path.
        if (!owned(value)) {
            self.fail(.borrowed_payload);
            return;
        }
        self.pushBytes(family, operation, std.mem.asBytes(&value), &.{});
    }
    pub fn pcm(self: *Lane, comptime family: Family, operation: u64, epoch: u64, first_frame: u64, channels: u16, samples: []const f32) void {
        if (comptime family != .submitted_pcm and family != .discarded_pcm) @compileError("PCM family required");
        if (self.role != .render or channels != 2 or samples.len == 0 or samples.len % channels != 0 or samples.len > 8192) {
            self.fail(.payload_bound);
            return;
        }
        const header: Pcm = .{ .epoch = epoch, .first_frame = first_frame, .channels = channels, .samples = @intCast(samples.len) };
        self.pushBytes(family, operation, std.mem.asBytes(&header), std.mem.sliceAsBytes(samples));
    }
    fn pushBytes(self: *Lane, family: Family, operation: u64, first: []const u8, second: []const u8) void {
        self.attempted +|= 1;
        if (self.failure.load(.monotonic) != .none) return;
        const count = std.math.add(usize, first.len, second.len) catch {
            self.fail(.payload_bound);
            return;
        };
        if (count > max_payload or self.ordinal == std.math.maxInt(u64) or self.byte_tail > std.math.maxInt(u64) - count) {
            self.fail(.ordinal_overflow);
            return;
        }
        const head = self.consumed.load(.acquire);
        const byte_head = self.bytes_consumed.load(.acquire);
        if (head > self.ordinal or byte_head > self.byte_tail or self.ordinal - head >= queue_records or self.byte_tail - byte_head > queue_bytes - count) {
            self.fail(.queue_full);
            return;
        }
        self.copyIn(self.byte_tail, first);
        self.copyIn(self.byte_tail + first.len, second);
        self.descriptors[@intCast(self.ordinal % queue_records)] = .{ .byte_start = self.byte_tail, .ordinal = self.ordinal + 1, .operation = operation, .length = @intCast(count), .family = family };
        self.byte_tail += count;
        self.ordinal += 1;
        self.peak_bytes = @max(self.peak_bytes, self.byte_tail - byte_head);
        self.peak_records = @max(self.peak_records, self.ordinal - head);
        self.published.store(self.ordinal, .release);
    }
    fn copyIn(self: *Lane, offset: u64, bytes: []const u8) void {
        const start: usize = @intCast(offset % queue_bytes);
        const first = @min(bytes.len, queue_bytes - start);
        @memcpy(self.bytes[start..][0..first], bytes[0..first]);
        @memcpy(self.bytes[0 .. bytes.len - first], bytes[first..]);
    }
    pub fn pop(self: *Lane, scratch: *[max_payload]u8) !?struct { descriptor: Descriptor, payload: []const u8 } {
        const tail = self.published.load(.acquire);
        if (tail == self.read_ordinal) return null;
        if (tail < self.read_ordinal or tail - self.read_ordinal > queue_records) return error.HostQueueOrder;
        const d = self.descriptors[@intCast(self.read_ordinal % queue_records)];
        if (d.ordinal != self.read_ordinal + 1 or d.byte_start != self.read_bytes or d.length > max_payload or d.reserved != 0 or roleFor(d.family) != self.role) return error.HostQueueOrder;
        const start: usize = @intCast(d.byte_start % queue_bytes);
        const first = @min(d.length, queue_bytes - start);
        @memcpy(scratch[0..first], self.bytes[start..][0..first]);
        @memcpy(scratch[first..d.length], self.bytes[0 .. d.length - first]);
        self.read_bytes = std.math.add(u64, self.read_bytes, d.length) catch return error.HostQueueOrder;
        self.read_ordinal += 1;
        self.bytes_consumed.store(self.read_bytes, .release);
        self.consumed.store(self.read_ordinal, .release);
        return .{ .descriptor = d, .payload = scratch[0..d.length] };
    }
};
/// Recursive ownership check, not serialization. No pointed-to memory is read.
/// The exact pointer-bearing identity returns are copied by value and resolved
/// from their actual values by the consumer before fallible file encoding.
fn owned(value: anytype) bool {
    const T = @TypeOf(value);
    return switch (@typeInfo(T)) {
        .pointer => |p| switch (p.size) {
            .slice => value.len == 0,
            .one => true,
            else => false,
        },
        .optional => if (value) |v| owned(v) else true,
        .error_union => if (value) |v| owned(v) else |_| true,
        .@"struct" => |s| blk: {
            inline for (s.fields) |field| if (!owned(@field(value, field.name))) break :blk false;
            break :blk true;
        },
        .@"union" => |u| blk: {
            const tag = std.meta.activeTag(value);
            inline for (u.fields) |field| if (std.mem.eql(u8, @tagName(tag), field.name)) break :blk owned(@field(value, field.name));
            break :blk false;
        },
        .array => blk: {
            for (value) |v| if (!owned(v)) break :blk false;
            break :blk true;
        },
        .int, .bool, .float, .@"enum", .error_set, .void => true,
        else => @compileError("unowned Host callback payload: " ++ @typeName(T)),
    };
}

// Consumer-only static pruning. Slices still require their original empty
// check; no pointed-to object is inspected and producer owned()/push is unchanged.
fn needsPointerRetain(comptime T: type) bool {
    @setEvalBranchQuota(100_000);
    return switch (@typeInfo(T)) {
        .pointer => true,
        .optional => |o| needsPointerRetain(o.child),
        .error_union => |e| needsPointerRetain(e.payload),
        .array => |a| a.len != 0 and needsPointerRetain(a.child),
        .@"struct" => |v| blk: {
            inline for (v.fields) |field| if (needsPointerRetain(field.type)) break :blk true;
            break :blk false;
        },
        .@"union" => |v| blk: {
            inline for (v.fields) |field| if (needsPointerRetain(field.type)) break :blk true;
            break :blk false;
        },
        .int, .bool, .float, .@"enum", .error_set, .void => false,
        else => @compileError("Host pointer traversal type"),
    };
}
fn namedEnumCode(comptime T: type, comptime value: T) u16 {
    @setEvalBranchQuota(100_000);
    const fields = @typeInfo(T).@"enum".fields;
    if (fields.len > std.math.maxInt(u16)) @compileError("Host enum name table bound");
    for (fields, 0..) |field, index| if (@intFromEnum(value) == field.value) return index + 1;
    @compileError("Host enum value outside the named table");
}
fn namedEnumValues(comptime T: type) [@typeInfo(T).@"enum".fields.len]T {
    const fields = @typeInfo(T).@"enum".fields;
    if (fields.len > std.math.maxInt(u16)) @compileError("Host enum name table bound");
    var values: [fields.len]T = undefined;
    for (fields, 0..) |field, index| values[index] = @enumFromInt(field.value);
    return values;
}

/// Consumer-owned observation correspondence. Addresses are compared locally
/// and never serialized or dereferenced. These are observed identity references,
/// not engine handles or allocation authority for a future owner.
const Pointers = struct {
    addresses: [64]usize = undefined,
    count: u16 = 0,
    fn bind(self: *Pointers, address: usize) !u16 {
        if (address == 0) return error.HostPointerIdentity;
        for (self.addresses[0..self.count], 0..) |previous, i| if (previous == address) return @intCast(i + 1);
        if (self.count == self.addresses.len) return error.HostPointerBound;
        self.addresses[self.count] = address;
        self.count += 1;
        return self.count;
    }
    /// Commit the actual copied correspondence before any fallible encoding.
    fn retain(self: *Pointers, value: anytype) !void {
        const T = @TypeOf(value);
        if (comptime !needsPointerRetain(T)) return;
        switch (@typeInfo(T)) {
            .pointer => |p| switch (p.size) {
                .one => {
                    _ = try self.bind(@intFromPtr(value));
                },
                .slice => if (value.len != 0) return error.HostBorrowedPayload,
                else => @compileError("Host pointer kind"),
            },
            .optional => if (value) |v| try self.retain(v),
            .error_union => if (value) |v| try self.retain(v) else |_| {},
            .@"struct" => |s| inline for (s.fields) |field| try self.retain(@field(value, field.name)),
            .@"union" => switch (value) {
                inline else => |payload| try self.retain(payload),
            },
            .array => for (value) |v| try self.retain(v),
            .int, .bool, .float, .@"enum", .error_set, .void => {},
            else => @compileError("Host pointer traversal type"),
        }
    }
};
fn integerType(comptime T: type) type {
    const i = @typeInfo(T).int;
    return std.meta.Int(i.signedness, @max(8, std.mem.alignForward(u16, i.bits, 8)));
}
fn stableExternal(comptime T: type) bool {
    return T == stream.OfflineClockSample or T == @FieldType(stream.WorkerFact, "clock") or T == @FieldType(stream.WorkerFact, "source_read");
}
fn ordinalField(comptime T: type, comptime name: []const u8) bool {
    return !stableExternal(T) and (std.mem.eql(u8, name, "error_code") or std.mem.eql(u8, name, "service_error"));
}
fn nativeErrorName(raw: u32) ![]const u8 {
    if (raw == 0) return "";
    inline for (@typeInfo(stream.Error).error_set.?) |field| {
        const value = @field(stream.Error, field.name);
        if (raw == @intFromError(value)) return @errorName(value);
    }
    return error.HostUnknownNativeError;
}
/// An explicit family allowlist selects T. Within that exact same-build schema,
/// enum codes are the checked 1-based declaration-name table, never native enum
/// ordinals. The schema hash binds names, native values and all field types.
/// Non-exhaustive ID enums retain their declared integer ID representation.
const ValueEncoder = struct {
    scalar: codec.Encoder,
    pointers: *Pointers,
    fn name(self: *ValueEncoder, value: []const u8) !void {
        if (value.len > 96) return error.HostErrorNameBound;
        try self.scalar.put(@as(u8, @intCast(value.len)));
        for (value) |byte| try self.scalar.put(byte);
    }
    fn put(self: *ValueEncoder, value: anytype) !void {
        const T = @TypeOf(value);
        if (T == native.Role) {
            try self.scalar.put(wireRole(value));
            return;
        }
        switch (@typeInfo(T)) {
            .int => try self.scalar.put(@as(integerType(T), value)),
            .bool => try self.scalar.put(value),
            .float => |v| try self.scalar.put(@as(std.meta.Int(.unsigned, v.bits), @bitCast(value))),
            .@"enum" => |e| {
                if (!e.is_exhaustive) {
                    try self.put(@intFromEnum(value));
                    return;
                }
                switch (value) {
                    inline else => |known| try self.scalar.put(comptime namedEnumCode(T, known)),
                }
            },
            .array => for (value) |v| try self.put(v),
            .@"struct" => |s| inline for (s.fields) |field| {
                if (comptime ordinalField(T, field.name)) {
                    if (field.type != u32) @compileError("native error field changed");
                    try self.name(try nativeErrorName(@field(value, field.name)));
                } else try self.put(@field(value, field.name));
            },
            .optional => {
                try self.scalar.put(value != null);
                if (value) |v| try self.put(v);
            },
            .@"union" => switch (value) {
                inline else => |payload, tag| {
                    try self.put(tag);
                    try self.put(payload);
                },
            },
            .error_set => try self.name(@errorName(value)),
            .error_union => if (value) |v| {
                try self.scalar.put(true);
                try self.put(v);
            } else |err| {
                try self.scalar.put(false);
                try self.name(@errorName(err));
            },
            .pointer => |p| switch (p.size) {
                .one => try self.scalar.put(try self.pointers.bind(@intFromPtr(value))),
                .slice => {
                    if (value.len != 0) return error.HostBorrowedPayload;
                    try self.scalar.put(@as(u32, 0));
                },
                else => @compileError("Host noncanonical pointer"),
            },
            .void => {},
            else => @compileError("Host noncanonical native type: " ++ @typeName(T)),
        }
    }
};
const ValueReader = struct {
    scalar: codec.Decoder,
    pointer_count: *u16,
    fn name(self: *ValueReader, allow_empty: bool) ![]const u8 {
        const size = try self.scalar.get(u8);
        if (size > 96 or (!allow_empty and size == 0) or size > self.scalar.bytes.len - self.scalar.offset) return error.HostErrorName;
        const value = self.scalar.bytes[self.scalar.offset..][0..size];
        for (value) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_') return error.HostErrorName;
        self.scalar.offset += size;
        return value;
    }
    fn enumTag(self: *ValueReader, comptime T: type) !T {
        const e = @typeInfo(T).@"enum";
        if (T == native.Role) return nativeRole(try self.scalar.get(Role));
        if (!e.is_exhaustive) return @enumFromInt(try self.scalar.get(integerType(e.tag_type)));
        const code = try self.scalar.get(u16);
        const values = comptime namedEnumValues(T);
        if (code == 0 or code > values.len) return error.HostEnum;
        return values[code - 1];
    }
    fn get(self: *ValueReader, comptime T: type) !T {
        return switch (@typeInfo(T)) {
            .int => std.math.cast(T, try self.scalar.get(integerType(T))) orelse error.HostInteger,
            .bool => try self.scalar.get(bool),
            .float => |v| @bitCast(try self.scalar.get(std.meta.Int(.unsigned, v.bits))),
            .@"enum" => try self.enumTag(T),
            .array => |array| blk: {
                var out: T = undefined;
                for (&out) |*v| v.* = try self.get(array.child);
                break :blk out;
            },
            .@"struct" => |s| blk: {
                var out: T = undefined;
                inline for (s.fields) |field| {
                    if (comptime ordinalField(T, field.name)) {
                        const name_value = try self.name(true);
                        @field(out, field.name) = if (name_value.len == 0) 0 else error_value: {
                            inline for (@typeInfo(stream.Error).error_set.?) |err| if (std.mem.eql(u8, name_value, err.name)) break :error_value @intFromError(@field(stream.Error, err.name));
                            return error.HostUnknownNativeError;
                        };
                    } else @field(out, field.name) = try self.get(field.type);
                }
                break :blk out;
            },
            .optional => |o| if (try self.scalar.get(bool)) try self.get(o.child) else null,
            .@"union" => |u| blk: {
                const tag = try self.enumTag(u.tag_type.?);
                switch (tag) {
                    inline else => |known| break :blk @unionInit(T, @tagName(known), try self.get(@FieldType(T, @tagName(known)))),
                }
            },
            .void => {},
            else => @compileError("Host decoded value is not an owned scalar: " ++ @typeName(T)),
        };
    }
    /// Validation does not construct pointer-bearing native returns. Those
    /// remain output-only source facts, never capabilities supplied to Runtime.
    fn validate(self: *ValueReader, comptime T: type) !void {
        switch (@typeInfo(T)) {
            .int => {
                const raw = try self.scalar.get(integerType(T));
                if (std.math.cast(T, raw) == null) return error.HostInteger;
            },
            .bool => {
                _ = try self.scalar.get(bool);
            },
            .float => |v| {
                _ = try self.scalar.get(std.meta.Int(.unsigned, v.bits));
            },
            .@"enum" => {
                _ = try self.enumTag(T);
            },
            .array => |array| for (0..array.len) |_| try self.validate(array.child),
            .@"struct" => |s| inline for (s.fields) |field| {
                if (comptime ordinalField(T, field.name)) {
                    const value = try self.name(true);
                    if (value.len != 0) {
                        var found = false;
                        inline for (@typeInfo(stream.Error).error_set.?) |err| if (std.mem.eql(u8, value, err.name)) {
                            found = true;
                        };
                        if (!found) return error.HostUnknownNativeError;
                    }
                } else try self.validate(field.type);
            },
            .optional => |o| if (try self.scalar.get(bool)) try self.validate(o.child),
            .@"union" => |u| {
                const tag = try self.enumTag(u.tag_type.?);
                switch (tag) {
                    inline else => |known| try self.validate(@FieldType(T, @tagName(known))),
                }
            },
            .error_set => {
                _ = try self.name(false);
            },
            .error_union => |eu| if (try self.scalar.get(bool)) try self.validate(eu.payload) else {
                _ = try self.name(false);
            },
            .pointer => |p| switch (p.size) {
                .one => {
                    const ref = try self.scalar.get(u16);
                    if (ref == 0 or ref > 64 or ref > self.pointer_count.* + 1) return error.HostPointerIdentity;
                    self.pointer_count.* = @max(self.pointer_count.*, ref);
                },
                .slice => if (try self.scalar.get(u32) != 0) return error.HostBorrowedPayload,
                else => @compileError("Host pointer validation type"),
            },
            .void => {},
            else => @compileError("Host native validation type"),
        }
    }
};
fn nativeValue(comptime T: type, bytes: []const u8) !T {
    if (bytes.len != @sizeOf(T)) return error.HostNativePayload;
    var result: T = undefined;
    @memcpy(std.mem.asBytes(&result), bytes);
    return result;
}
fn digest(bytes: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    Sha.hash(bytes, &out, .{});
    return out;
}
fn hashValue(hash: Sha) [32]u8 {
    var copy = hash;
    var out: [32]u8 = undefined;
    copy.final(&out);
    return out;
}
fn schemaType(comptime T: type, hash: *Sha) void {
    hash.update(@typeName(T));
    hash.update("\x00");
    switch (@typeInfo(T)) {
        .@"struct" => |s| inline for (s.fields) |field| {
            hash.update(field.name);
            hash.update("\x00");
            schemaType(field.type, hash);
        },
        .@"union" => |u| {
            schemaType(u.tag_type.?, hash);
            inline for (u.fields) |field| {
                hash.update(field.name);
                hash.update("\x00");
                schemaType(field.type, hash);
            }
        },
        .@"enum" => |e| {
            schemaType(e.tag_type, hash);
            inline for (e.fields) |field| {
                hash.update(field.name);
                hash.update("\x00");
                hash.update(std.fmt.comptimePrint("{d};", .{field.value}));
            }
        },
        .array => |v| schemaType(v.child, hash),
        .optional => |v| schemaType(v.child, hash),
        .error_union => |v| {
            schemaType(v.payload, hash);
            schemaType(v.error_set, hash);
        },
        .pointer => {}, // Never recurse into pointed-to Runtime ownership.
        .int, .float, .bool, .void, .error_set => {},
        else => @compileError("Host schema type"),
    }
}
pub fn schemaHash() [32]u8 {
    @setEvalBranchQuota(100_000);
    var hash = Sha.init(.{});
    hash.update("private-actual-host-source-v1\x00named-enum-table-v1\x00");
    schemaType(native.Record, &hash);
    inline for (std.meta.fields(Family)) |field| {
        hash.update(field.name);
        hash.update("\x00");
        schemaType(Payload(@enumFromInt(field.value)), &hash);
    }
    return hashValue(hash);
}

pub const missing_render_span: u64 = 1 << 0;
pub const missing_render_locals: u64 = 1 << 1;
pub const missing_ui_handoffs: u64 = 1 << 2;
pub const missing_semantic_rules: u64 = 1 << 3;
// These are semantic obligations, even when the raw family is now retained.
// Address labels and the independently drained native/typed streams never
// discharge allocation lifetime or endpoint correspondence by themselves.
pub const missing_provider_provenance: u64 = 16;
pub const missing_identity_lifetimes: u64 = 32;
pub const missing_typed_scalar_correspondence: u64 = 64;
pub const unresolved = missing_render_span | missing_render_locals | missing_ui_handoffs | missing_semantic_rules | missing_provider_provenance | missing_identity_lifetimes | missing_typed_scalar_correspondence;
const Header = struct {
    magic: [8]u8 = "SMEHCP01".*,
    version: u16 = 1,
    scope: u16 = 3,
    role: Role,
    complete: bool = false,
    publication: bool = false,
    unresolved_families: u64 = unresolved,
    build: [32]u8,
    bank: [32]u8,
    schema: [32]u8,
    byte_limit: u64 = file_limit,
    native_limit: u64 = max_native_records,
    frame_limit: u64 = max_wire_frames,
    payload_limit: u32 = max_payload,
};
const Kind = enum(u8) { typed = 1, native_record = 2, native_scan = 3, terminal = 255 };
const Prefix = struct { kind: Kind, family: u16, wire: u64, ordinal: u64, operation: u64, bytes: u32 };
const header_bytes = codec.maxSize(Header) + 32;
const prefix_bytes = codec.maxSize(Prefix);
pub const Stats = struct {
    native_records: u64 = 0,
    native_operations: u64 = 0,
    typed_records: u64 = 0,
    typed_bytes: u64 = 0,
    control_calls: u64 = 0,
    callbacks: u64 = 0,
    wire_frames: u64 = 0,
    submitted_frames: u64 = 0,
    discarded_frames: u64 = 0,
    bytes: u64 = 0,
    digest: [32]u8 = @splat(0),
};
// Called only after complete typed encoding/validation. These source-bounded
// counters do not select engine calls or infer callback-to-quantum identity.
fn countTyped(stats: *Stats, family: Family, bytes: []const u8) !void {
    var unused_pointers: u16 = 0;
    var dec: ValueReader = .{ .scalar = .{ .bytes = bytes }, .pointer_count = &unused_pointers };
    if (family == .control_event) {
        const tag = try dec.enumTag(std.meta.Tag(C.ControlEvent));
        if (tag == .enter) {
            // ControlEntry.call_id is the first frozen field; the rest was
            // fully validated without constructing native capabilities.
            comptime {
                if (!std.mem.eql(u8, std.meta.fields(C.ControlEntry)[0].name, "call_id") or @FieldType(C.ControlEntry, "call_id") != u64) @compileError("ControlEntry prefix changed");
            }
            const call = try dec.get(u64);
            if (call != stats.control_calls + 1 or call > max_calls) return error.HostCallBound;
            stats.control_calls = call;
        }
    } else if (family == .render_event) {
        const tag = try dec.enumTag(std.meta.Tag(C.RenderEvent));
        if (tag == .enter) {
            const entry = try dec.get(@FieldType(C.RenderEvent, "enter"));
            if (entry.source == .callback) {
                if (stats.callbacks == max_callbacks) return error.HostCallbackBound;
                stats.callbacks += 1;
            }
        }
    }
}
const Terminal = struct {
    native_records: u64,
    native_operations: u64,
    typed_records: u64,
    submitted_frames: u64,
    discarded_frames: u64,
    producer_failure: Failure,
    scalar_failure: native.Failure,
    semantic_complete: bool = false,
    unresolved_families: u64 = unresolved,
    prefix_digest: [32]u8,
};
const Scan = struct {
    sequence: u64,
    operation: u64,
    ordinal: u64,
    site: native.Site,
    first_slot: u16,
    count: u8 = 0,
    states: [12]u8 = @splat(0),
};
const NativeGrammar = struct {
    sequence: u64 = 0,
    operation: u64 = 0,
    active: ?u64 = null,
    ordinal: u64 = 0,
    operations: u64 = 0,
    fn accept(self: *NativeGrammar, role: Role, value: native.Record) !void {
        if (wireRole(value.role) != role or value.sequence != self.sequence + 1 or value.sequence > max_native_records) return error.HostNativeOrder;
        switch (value.kind) {
            .begin => {
                if (self.active != null or value.operation != self.operation + 1 or value.point_ordinal != 1 or value.site != null or value.edge != .before or value.index != 0 or value.generation != 0 or value.value != null or value.point_count != 0 or value.result_code != 0 or value.operation > max_calls) return error.HostNativeBegin;
                self.operation = value.operation;
                self.active = value.operation;
                self.ordinal = 1;
                self.operations += 1;
            },
            .point => {
                if (self.active != value.operation or value.point_ordinal != self.ordinal + 1 or value.site == null or value.point_count != 0 or value.result_code != 0) return error.HostNativePoint;
                self.ordinal += 1;
            },
            .end => {
                if (self.active != value.operation or value.point_ordinal != self.ordinal + 1 or value.point_count != value.point_ordinal or value.site != null or value.edge != .after or value.index != 0 or value.generation != 0 or value.value != null or value.result_code > 1) return error.HostNativeEnd;
                self.active = null;
                self.ordinal = 0;
            },
        }
        self.sequence = value.sequence;
    }
};
fn isScan(value: native.Record, edge: native.Edge) bool {
    if (value.kind != .point or value.edge != edge or value.generation != 0 or value.index >= 48) return false;
    const site = value.site orelse return false;
    if (site != .service_worker_scan and site != .service_acceptance_scan and site != .service_readiness_job) return false;
    if (site == .service_worker_scan and value.role != .worker) return false;
    if (site != .service_worker_scan and value.role != .control) return false;
    return if (edge == .before) value.value == null else value.value != null and value.value.? <= 3;
}
fn scanRecord(role: Role, scan: Scan, pair: usize, edge: native.Edge) native.Record {
    const after: u64 = @intFromBool(edge == .after);
    return .{ .role = nativeRole(role), .sequence = scan.sequence + pair * 2 + after, .operation = scan.operation, .point_ordinal = scan.ordinal + pair * 2 + after, .kind = .point, .site = scan.site, .edge = edge, .index = scan.first_slot + pair, .value = if (edge == .before) null else @as(u64, (scan.states[pair / 4] >> @as(u3, @intCast((pair % 4) * 2))) & 3) };
}
/// File handles belong to UI. Descriptor order and scalar sequence remain two
/// independent original streams; write interleaving carries no causal meaning.
pub const Budget = struct { bytes: u64 = 0 };
const BatchTiming = struct {
    batches: u64 = 0,
    records: u64 = 0,
    nanoseconds: u64 = 0,
    max_nanoseconds: u64 = 0,
    fn add(self: *BatchTiming, began: std.Io.Timestamp, records: u64) void {
        const ns = elapsedNs(began, std.Io.Clock.awake.now(t.io));
        self.batches +|= 1;
        self.records +|= records;
        self.nanoseconds +|= ns;
        self.max_nanoseconds = @max(self.max_nanoseconds, ns);
    }
};
fn elapsedNs(began: std.Io.Timestamp, ended: std.Io.Timestamp) u64 {
    const ns = began.durationTo(ended).nanoseconds;
    return if (ns <= 0) 0 else @intCast(@min(ns, @as(i96, std.math.maxInt(u64))));
}
const TurnTiming = struct {
    turns: u64 = 0,
    first: ?std.Io.Timestamp = null,
    nanoseconds: u64 = 0,
    max_nanoseconds: u64 = 0,
    fn end(self: *TurnTiming, began: std.Io.Timestamp) void {
        const ns = elapsedNs(began, std.Io.Clock.awake.now(t.io));
        self.nanoseconds +|= ns;
        self.max_nanoseconds = @max(self.max_nanoseconds, ns);
    }
};
pub const Writer = struct {
    budget: *Budget,
    file: std.Io.File,
    role: Role,
    header: Header,
    pointers: Pointers = .{},
    hash: Sha = Sha.init(.{}),
    stats: Stats = .{},
    grammar: NativeGrammar = .{},
    before: ?native.Record = null,
    scan: ?Scan = null,
    buffer: [max_payload + prefix_bytes + 32]u8 = undefined,
    scratch: [max_payload]u8 = undefined,
    // Sole UI consumer only. Canonical bytes/hash ordering is unchanged.
    output_batch: [output_batch_bytes]u8 = undefined,
    output_used: usize = 0,
    batch_flushes: u64 = 0,
    native_backlog_observed: usize = 0, // sampled lower bound, not producer high-water
    native_timing: BatchTiming = .{},
    typed_timing: BatchTiming = .{},
    io_failure: ?anyerror = null,
    sealed: bool = false,
    pub fn init(file: std.Io.File, role: Role, build: [32]u8, bank: [32]u8, budget: *Budget) !Writer {
        var self: Writer = .{ .budget = budget, .file = file, .role = role, .header = .{ .role = role, .build = build, .bank = bank, .schema = schemaHash() } };
        var bytes: [header_bytes]u8 = undefined;
        var enc: codec.Encoder = .{ .bytes = bytes[0 .. header_bytes - 32] };
        try enc.put(self.header);
        if (enc.offset != header_bytes - 32) return error.HostHeader;
        @memcpy(bytes[header_bytes - 32 ..], &digest(bytes[0 .. header_bytes - 32]));
        try self.write(&bytes);
        return self;
    }
    fn write(self: *Writer, bytes: []const u8) !void {
        if (self.io_failure) |first| return first;
        if (self.sealed or self.stats.bytes > file_limit or bytes.len > file_limit - self.stats.bytes) return error.HostFileBound;
        if (self.budget.bytes > file_limit or bytes.len > file_limit - self.budget.bytes) return error.HostCorpusBound;
        self.budget.bytes += bytes.len; // Reserve before a possibly partial write.
        var rest = bytes;
        while (rest.len != 0) {
            const count = @min(rest.len, self.output_batch.len - self.output_used);
            @memcpy(self.output_batch[self.output_used..][0..count], rest[0..count]);
            self.output_used += count;
            rest = rest[count..];
            if (self.output_used == self.output_batch.len) try self.flushOutput();
        }
        self.hash.update(bytes);
        self.stats.bytes += bytes.len;
    }
    fn flushOutput(self: *Writer) !void {
        if (self.io_failure) |first| return first;
        if (self.output_used == 0) return;
        self.file.writeStreamingAll(t.io, self.output_batch[0..self.output_used]) catch |err| {
            self.io_failure = err;
            return err; // Never retry a possibly partially written batch.
        };
        self.batch_flushes += 1;
        self.output_used = 0;
    }
    fn frame(self: *Writer, kind: Kind, family: u16, ordinal: u64, operation: u64, size: usize) !void {
        if (size > max_payload or self.stats.wire_frames == max_wire_frames) return error.HostFrameBound;
        var enc: codec.Encoder = .{ .bytes = self.buffer[0..prefix_bytes] };
        try enc.put(Prefix{ .kind = kind, .family = family, .wire = self.stats.wire_frames + 1, .ordinal = ordinal, .operation = operation, .bytes = @intCast(size) });
        @memcpy(self.buffer[prefix_bytes + size ..][0..32], &digest(self.buffer[0 .. prefix_bytes + size]));
        try self.write(self.buffer[0 .. prefix_bytes + size + 32]);
        self.stats.wire_frames += 1;
    }
    fn value(self: *Writer, kind: Kind, family: u16, ordinal: u64, operation: u64, payload: anytype) !void {
        try self.pointers.retain(payload);
        var enc: ValueEncoder = .{ .scalar = .{ .bytes = self.buffer[prefix_bytes .. prefix_bytes + max_payload] }, .pointers = &self.pointers };
        try enc.put(payload);
        try self.frame(kind, family, ordinal, operation, enc.scalar.offset);
    }
    pub fn typed(self: *Writer, d: Descriptor, bytes: []const u8) !void {
        const before_bytes = self.stats.bytes;
        if (d.ordinal != self.stats.typed_records + 1 or d.reserved != 0 or d.length != bytes.len or roleFor(d.family) != self.role) return error.HostTypedOrder;
        switch (d.family) {
            inline else => |family| {
                const T = Payload(family);
                if (comptime family == .submitted_pcm or family == .discarded_pcm) {
                    if (bytes.len < @sizeOf(Pcm)) return error.HostPcm;
                    const header = try nativeValue(Pcm, bytes[0..@sizeOf(Pcm)]);
                    const count = std.math.mul(usize, header.samples, 4) catch return error.HostPcm;
                    if (header.channels != 2 or header.samples == 0 or header.samples > 8192 or header.samples % 2 != 0 or bytes.len - @sizeOf(Pcm) != count) return error.HostPcm;
                    var enc: ValueEncoder = .{ .scalar = .{ .bytes = self.buffer[prefix_bytes .. prefix_bytes + max_payload] }, .pointers = &self.pointers };
                    try enc.put(header);
                    var offset: usize = @sizeOf(Pcm);
                    for (0..header.samples) |_| {
                        var sample: f32 = undefined;
                        @memcpy(std.mem.asBytes(&sample), bytes[offset..][0..4]);
                        offset += 4;
                        try enc.put(sample);
                    }
                    try self.frame(.typed, @intFromEnum(family), d.ordinal, d.operation, enc.scalar.offset);
                    const frames = header.samples / header.channels;
                    if (family == .submitted_pcm) self.stats.submitted_frames = try std.math.add(u64, self.stats.submitted_frames, frames) else self.stats.discarded_frames = try std.math.add(u64, self.stats.discarded_frames, frames);
                    if (self.stats.submitted_frames + self.stats.discarded_frames > max_frames) return error.HostPcmBound;
                } else {
                    const actual = try nativeValue(T, bytes);
                    if (comptime family == .render_event) if (actual == .cleanup_pcm) return error.HostBorrowedPayload;
                    if (comptime family == .render_fact) if (actual == .stream_attempt) {
                        const expected_error: u32 = if (actual.stream_attempt.err) |err| @intFromError(err) else 0;
                        if (actual.stream_attempt.value.error_code != expected_error) return error.HostNativeErrorIdentity;
                    };
                    try self.value(.typed, @intFromEnum(family), d.ordinal, d.operation, actual);
                }
            },
        }
        const payload_bytes = self.stats.bytes - before_bytes - prefix_bytes - 32;
        try countTyped(&self.stats, d.family, self.buffer[prefix_bytes..][0..@intCast(payload_bytes)]);
        self.stats.typed_records += 1;
        self.stats.typed_bytes += payload_bytes;
    }
    fn flushScan(self: *Writer) !void {
        if (self.scan) |scan| {
            try self.value(.native_scan, 0, scan.sequence, scan.operation, scan);
            self.scan = null;
        }
    }
    fn single(self: *Writer, record: native.Record) !void {
        try self.flushScan();
        try self.value(.native_record, 0, record.sequence, record.operation, record);
    }
    pub fn scalar(self: *Writer, record: native.Record) !void {
        try self.grammar.accept(self.role, record);
        self.stats.native_records = self.grammar.sequence;
        self.stats.native_operations = self.grammar.operations;
        if (self.before) |before| {
            self.before = null;
            if (isScan(record, .after) and record.sequence == before.sequence + 1 and record.operation == before.operation and record.point_ordinal == before.point_ordinal + 1 and record.index == before.index and record.site == before.site) {
                if (self.scan) |scan| if (scan.count == 48 or scan.site != before.site.? or scan.operation != before.operation or
                    scan.sequence + @as(u64, scan.count) * 2 != before.sequence or scan.ordinal + @as(u64, scan.count) * 2 != before.point_ordinal or scan.first_slot + scan.count != before.index)
                {
                    try self.flushScan();
                };
                if (self.scan == null) self.scan = .{ .sequence = before.sequence, .operation = before.operation, .ordinal = before.point_ordinal, .site = before.site.?, .first_slot = @intCast(before.index) };
                const n = self.scan.?.count;
                self.scan.?.states[n / 4] |= @as(u8, @intCast(record.value.?)) << @as(u3, @intCast((n % 4) * 2));
                self.scan.?.count += 1;
                return;
            }
            try self.single(before);
        }
        if (isScan(record, .before)) self.before = record else try self.single(record);
    }
    pub fn drain(self: *Writer, lane: *Lane, collector: *native.RoleCollector) !void {
        while (collector.pop()) |record| try self.scalar(record);
        while (try lane.pop(&self.scratch)) |record| try self.typed(record.descriptor, record.payload);
    }
    /// Call only after the real Host joins. Evidence health never grants that
    /// custody, and failures leave the original cleanup obligations unchanged.
    pub fn finish(self: *Writer, lane: *Lane, collector: *native.RoleCollector) !Stats {
        if (self.io_failure) |first| return first;
        try self.drain(lane, collector);
        if (self.before) |before| {
            self.before = null;
            try self.single(before);
        }
        try self.flushScan();
        if (self.grammar.active != null or lane.published.load(.acquire) != lane.consumed.load(.acquire)) return error.HostUnclosedProducer;
        const terminal: Terminal = .{ .native_records = self.stats.native_records, .native_operations = self.stats.native_operations, .typed_records = self.stats.typed_records, .submitted_frames = self.stats.submitted_frames, .discarded_frames = self.stats.discarded_frames, .producer_failure = lane.failure.load(.acquire), .scalar_failure = collector.failure.load(.acquire), .prefix_digest = hashValue(self.hash) };
        try self.value(.terminal, 0, 0, 0, terminal);
        self.stats.digest = hashValue(self.hash);
        // All canonical bytes must reach the original handle before any
        // readback or export. A failed flush cannot publish a success marker.
        try self.flushOutput();
        self.file.sync(t.io) catch |err| {
            self.io_failure = err;
            return err;
        };
        self.sealed = true;
        if (terminal.producer_failure != .none or terminal.scalar_failure != .none) return error.HostIncompleteProducer;
        return self.stats;
    }
};

pub fn executableHash() ![32]u8 {
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const len = try std.process.executablePath(t.io, &path);
    const file = try std.Io.Dir.openFileAbsolute(t.io, path[0..len], .{ .mode = .read_only });
    defer file.close(t.io);
    var bytes: [64 * 1024]u8 = undefined;
    var offset: u64 = 0;
    var hash = Sha.init(.{});
    while (true) {
        const count = try file.readPositionalAll(t.io, &bytes, offset);
        if (count == 0) break;
        if (count > file_limit - offset) return error.HostExecutableBound;
        offset += count;
        hash.update(bytes[0..count]);
    }
    if (offset == 0) return error.HostExecutableIdentity;
    return hashValue(hash);
}
pub const Reader = struct {
    buffer: [max_payload + prefix_bytes + 32]u8 = undefined,
    grammar: NativeGrammar = .{},
    stats: Stats = .{},
    hash: Sha = Sha.init(.{}),
    pointers: u16 = 0,
    pending_clock: ?Clock = null,
    clock_begin: ?struct { operation: u64, job: u64 } = null,
    fn read(self: *Reader, file: std.Io.File, bytes: []u8) !void {
        if (self.stats.bytes > file_limit or bytes.len > file_limit - self.stats.bytes) return error.HostFileBound;
        if (try file.readPositionalAll(t.io, bytes, self.stats.bytes) != bytes.len) return error.HostTruncated;
        self.stats.bytes += bytes.len;
    }
    fn payload(self: *Reader, prefix: Prefix, bytes: []const u8, role: Role) !void {
        const family = std.enums.fromInt(Family, prefix.family) orelse return error.HostFamily;
        if (roleFor(family) != role or prefix.ordinal != self.stats.typed_records + 1) return error.HostTypedOrder;
        var dec: ValueReader = .{ .scalar = .{ .bytes = bytes }, .pointer_count = &self.pointers };
        switch (family) {
            .submitted_pcm, .discarded_pcm => {
                const pcm = try dec.get(Pcm);
                if (role != .render or pcm.channels != 2 or pcm.samples == 0 or pcm.samples > 8192 or pcm.samples % 2 != 0 or prefix.operation == 0) return error.HostPcm;
                for (0..pcm.samples) |_| _ = try dec.get(f32);
                const frames = pcm.samples / pcm.channels;
                if (family == .submitted_pcm) self.stats.submitted_frames = try std.math.add(u64, self.stats.submitted_frames, frames) else self.stats.discarded_frames = try std.math.add(u64, self.stats.discarded_frames, frames);
                if (self.stats.submitted_frames + self.stats.discarded_frames > max_frames) return error.HostPcmBound;
            },
            .raw_clock => {
                const actual = try dec.get(Clock);
                if (prefix.operation == 0 or actual.job == 0 or actual.sample.error_code > @intFromEnum(stream.WorkerExternalError.clock_failure) or self.pending_clock != null) return error.HostClockIdentity;
                switch (actual.stage) {
                    .begin => {
                        if (self.clock_begin != null) return error.HostClockOrder;
                        self.clock_begin = .{ .operation = prefix.operation, .job = actual.job };
                    },
                    .end => {
                        const begin = self.clock_begin orelse return error.HostClockOrder;
                        if (begin.operation != prefix.operation or begin.job != actual.job) return error.HostClockIdentity;
                        self.clock_begin = null;
                    },
                }
                self.pending_clock = actual;
            },
            .worker_fact => {
                const actual = try dec.get(stream.WorkerFact);
                if (actual == .clock) {
                    const prior = self.pending_clock orelse return error.HostClockOrder;
                    const value = actual.clock;
                    if (value.stage != prior.stage or value.job != prior.job or value.value != prior.sample.value or value.available != prior.sample.available or value.error_code != prior.sample.error_code) return error.HostClockIdentity;
                    self.pending_clock = null;
                } else if (self.pending_clock != null) return error.HostClockOrder;
            },
            inline else => |tag| try dec.validate(Payload(tag)),
        }
        try dec.scalar.finish();
        try countTyped(&self.stats, family, bytes);
        self.stats.typed_records += 1;
        self.stats.typed_bytes += bytes.len;
    }
    pub fn preflight(self: *Reader, file: std.Io.File, role: Role, build: [32]u8, bank: [32]u8, expected: Stats) !Stats {
        self.* = .{};
        var header_raw: [header_bytes]u8 = undefined;
        try self.read(file, &header_raw);
        if (!std.mem.eql(u8, header_raw[header_bytes - 32 ..], &digest(header_raw[0 .. header_bytes - 32]))) return error.HostHash;
        var hd: codec.Decoder = .{ .bytes = header_raw[0 .. header_bytes - 32] };
        const header = try hd.get(Header);
        try hd.finish();
        if (!std.mem.eql(u8, &header.magic, "SMEHCP01") or header.version != 1 or header.scope != 3 or header.role != role or header.complete or header.publication or header.unresolved_families != unresolved or
            header.byte_limit != file_limit or header.native_limit != max_native_records or header.frame_limit != max_wire_frames or header.payload_limit != max_payload or
            !std.mem.eql(u8, &header.build, &build) or !std.mem.eql(u8, &header.bank, &bank) or !std.mem.eql(u8, &header.schema, &schemaHash())) return error.HostHeader;
        self.hash.update(&header_raw);
        while (true) {
            try self.read(file, self.buffer[0..prefix_bytes]);
            var pd: codec.Decoder = .{ .bytes = self.buffer[0..prefix_bytes] };
            const prefix = try pd.get(Prefix);
            try pd.finish();
            if (prefix.wire != self.stats.wire_frames + 1 or prefix.wire > max_wire_frames or prefix.bytes > max_payload) return error.HostFrameBound;
            const end = prefix_bytes + prefix.bytes;
            try self.read(file, self.buffer[prefix_bytes .. end + 32]);
            if (!std.mem.eql(u8, self.buffer[end..][0..32], &digest(self.buffer[0..end]))) return error.HostHash;
            const bytes = self.buffer[prefix_bytes..end];
            var dec: ValueReader = .{ .scalar = .{ .bytes = bytes }, .pointer_count = &self.pointers };
            switch (prefix.kind) {
                .typed => try self.payload(prefix, bytes, role),
                .native_record => {
                    if (prefix.family != 0) return error.HostFamily;
                    const value = try dec.get(native.Record);
                    try dec.scalar.finish();
                    if (value.sequence != prefix.ordinal or value.operation != prefix.operation) return error.HostNativeOrder;
                    try self.grammar.accept(role, value);
                },
                .native_scan => {
                    if (prefix.family != 0) return error.HostFamily;
                    const scan = try dec.get(Scan);
                    try dec.scalar.finish();
                    // Validate every untrusted addition before expansion. The
                    // admitted grammar is already bounded; no wrapped input is
                    // allowed to reach scanRecord or native accept arithmetic.
                    if (scan.sequence != prefix.ordinal or scan.operation != prefix.operation or
                        scan.count == 0 or scan.first_slot >= 48 or scan.count > 48 - scan.first_slot or
                        self.grammar.active != scan.operation or scan.sequence != self.grammar.sequence + 1 or
                        scan.ordinal != self.grammar.ordinal + 1 or
                        @as(u64, scan.count) * 2 > max_native_records - self.grammar.sequence or
                        @as(u64, scan.count) * 2 > std.math.maxInt(u64) - self.grammar.ordinal) return error.HostNativeScan;
                    for (scan.count..48) |i| if ((scan.states[i / 4] >> @as(u3, @intCast((i % 4) * 2))) & 3 != 0) return error.HostNativeScan;
                    for (0..scan.count) |i| {
                        const before = scanRecord(role, scan, i, .before);
                        const after = scanRecord(role, scan, i, .after);
                        if (!isScan(before, .before) or !isScan(after, .after)) return error.HostNativeScan;
                        try self.grammar.accept(role, before);
                        try self.grammar.accept(role, after);
                    }
                },
                .terminal => {
                    if (prefix.family != 0 or prefix.ordinal != 0 or prefix.operation != 0 or self.grammar.active != null or self.pending_clock != null or self.clock_begin != null) return error.HostTerminal;
                    const terminal = try dec.get(Terminal);
                    try dec.scalar.finish();
                    if (terminal.native_records != self.grammar.sequence or terminal.native_operations != self.grammar.operations or terminal.typed_records != self.stats.typed_records or terminal.submitted_frames != self.stats.submitted_frames or terminal.discarded_frames != self.stats.discarded_frames or terminal.producer_failure != .none or terminal.scalar_failure != .none or terminal.semantic_complete or terminal.unresolved_families != unresolved or !std.mem.eql(u8, &terminal.prefix_digest, &hashValue(self.hash))) return error.HostTerminal;
                    self.hash.update(self.buffer[0 .. end + 32]);
                    self.stats.wire_frames += 1;
                    var extra: [1]u8 = undefined;
                    if (try file.readPositionalAll(t.io, &extra, self.stats.bytes) != 0) return error.HostExtraBytes;
                    self.stats.native_records = self.grammar.sequence;
                    self.stats.native_operations = self.grammar.operations;
                    self.stats.digest = hashValue(self.hash);
                    if (!std.meta.eql(expected, self.stats)) return error.HostOriginalIdentity;
                    return self.stats;
                },
            }
            self.hash.update(self.buffer[0 .. end + 32]);
            self.stats.wire_frames += 1;
        }
    }
};
pub fn requireFreshAdmission() error{HostSemanticFamiliesIncomplete}!void {
    return error.HostSemanticFamiliesIncomplete;
}

pub const Corpus = struct {
    lanes: [3]Lane = .{ .{ .role = .control }, .{ .role = .worker }, .{ .role = .render } },
    writers: [3]Writer = undefined,
    files: [3]std.Io.File = undefined,
    opened: usize = 0,
    budget: Budget = .{},
    build: [32]u8 = undefined,
    bank: [32]u8 = undefined,
    failure: ?anyerror = null, // UI consumer only; never consulted by producers.
    next_drain_role: usize = 0,
    timing: TurnTiming = .{},
    final: [3]Stats = undefined,
    reader: Reader = .{},
    pub const names = [_][]const u8{ "control.bin", "worker.bin", "render.bin" };
    pub fn init(self: *Corpus, directory: std.Io.Dir, compiled: []const u8) !void {
        self.* = .{};
        if (compiled.len == 0 or compiled.len > bank_limit) return error.HostBankBound;
        self.build = try executableHash();
        self.bank = digest(compiled);
        self.budget.bytes = compiled.len + 8192; // fixed final capture-manifest reservation
        errdefer self.close();
        inline for (.{ Role.control, Role.worker, Role.render }, 0..) |role, index| {
            self.files[index] = try directory.createFile(t.io, names[index], .{ .read = true, .exclusive = true });
            self.opened += 1;
            self.writers[index] = try Writer.init(self.files[index], role, self.build, self.bank, &self.budget);
        }
    }
    pub fn close(self: *Corpus) void {
        for (self.files[0..self.opened]) |file| file.close(t.io);
        self.opened = 0;
    }
    fn fail(self: *Corpus, err: anyerror) void {
        if (self.failure == null) self.failure = err;
    }
    /// Only the consumer uses this snapshot. It may conservatively miss a
    /// just-published record, which is then observed on the next UI turn. It
    /// never gates a producer, supplies chronology or clears a failed lane.
    pub fn hasBacklog(self: *const Corpus, roles: native.Roles) bool {
        inline for (.{ Role.control, Role.worker, Role.render }, 0..) |role, index| {
            const collector = roles.get(nativeRole(role));
            if (collector.head.load(.acquire) != collector.tail.load(.monotonic) or
                self.lanes[index].published.load(.acquire) != self.lanes[index].consumed.load(.monotonic)) return true;
        }
        return false;
    }
    pub fn drain(self: *Corpus, roles: native.Roles) void {
        const began = std.Io.Clock.awake.now(t.io);
        if (self.timing.first == null) self.timing.first = began;
        const sample = self.timing.turns % 16 == 0;
        self.timing.turns +|= 1;
        defer self.timing.end(began);
        // Two clocks per turn, plus twelve in one sampled round every 16 turns.
        // No event clock, producer clock, or clock-derived execution decision.
        // A short fixed sweep returns to receipt/status polling rather than
        // hiding Stop/Close observation behind a 32-round catch-up batch.
        // The UI immediately drains again while ANY lane remains nonempty;
        // only an empty consumer snapshot permits the ordinary 1 ms pause.
        // This schedules only the non-RT consumer, never any audio producer.
        const start = self.next_drain_role;
        self.next_drain_role = (start + 1) % 3;
        for (0..4) |round| {
            var progressed = false;
            for (0..3) |offset| {
                const index = (start + offset) % 3;
                const role: Role = @enumFromInt(index);
                const collector = roles.get(nativeRole(role));
                const writer = &self.writers[index];
                const lane = &self.lanes[index];
                const head = collector.head.load(.acquire);
                const tail = collector.tail.load(.monotonic); // this sole consumer
                if (head >= tail) writer.native_backlog_observed = @max(writer.native_backlog_observed, head - tail);
                const native_began: ?std.Io.Timestamp = if (sample and round == 0) std.Io.Clock.awake.now(t.io) else null;
                var native_count: u64 = 0;
                for (0..256) |_| {
                    const record = collector.pop() orelse break;
                    progressed = true;
                    native_count += 1;
                    if (self.failure == null) writer.scalar(record) catch |err| self.fail(err);
                }
                if (native_began) |stamp| writer.native_timing.add(stamp, native_count);
                const typed_began: ?std.Io.Timestamp = if (sample and round == 0) std.Io.Clock.awake.now(t.io) else null;
                var typed_count: u64 = 0;
                for (0..32) |_| {
                    const copied = lane.pop(&writer.scratch) catch |err| {
                        self.fail(err);
                        break;
                    };
                    const item = copied orelse break;
                    progressed = true;
                    typed_count += 1;
                    if (self.failure == null) writer.typed(item.descriptor, item.payload) catch |err| self.fail(err);
                }
                if (typed_began) |stamp| writer.typed_timing.add(stamp, typed_count);
            }
            if (!progressed) break;
        }
    }
    pub fn finish(self: *Corpus, roles: native.Roles, compiled: []const u8) !void {
        self.drain(roles);
        if (self.failure) |err| {
            self.finishDiagnostic(roles, null, err);
            return err;
        }
        inline for (.{ Role.control, Role.worker, Role.render }, 0..) |role, index| {
            self.final[index] = self.writers[index].finish(&self.lanes[index], roles.get(nativeRole(role))) catch |err| {
                self.finishDiagnostic(roles, role, err);
                return err; // Preserve the exact first returned failure.
            };
            _ = self.reader.preflight(self.files[index], role, self.build, self.bank, self.final[index]) catch |err| {
                self.finishDiagnostic(roles, role, err);
                return err;
            };
        }
        if (self.budget.bytes > file_limit or !std.mem.eql(u8, &digest(compiled), &self.bank)) return error.HostCorpusBound;
        // This result is healthy bounded capture/readback only. The complete
        // semantic family set and genuinely fresh execution are still absent.
        try t.expectError(error.HostSemanticFamiliesIncomplete, requireFreshAdmission());
        try self.corruptionNegatives();
        // A negative never mutates original files; independently read them all
        // again before optional export or use by the later same-source builder.
        inline for (.{ Role.control, Role.worker, Role.render }, 0..) |role, index|
            _ = try self.reader.preflight(self.files[index], role, self.build, self.bank, self.final[index]);
        try self.exportCapture(compiled);
        self.printTiming();
        std.debug.print("actual-host-capture: corpus_bytes={d} fixed_recorder_bytes={d} unresolved=0x{x} fresh_admitted=false\n", .{ self.budget.bytes, @sizeOf(Corpus), unresolved });
        for (self.final, &self.lanes, 0..) |stats, *lane, index| {
            std.debug.print("actual-host-capture-role: role={s} native={d} operations={d} typed={d} typed_bytes={d} calls={d} callbacks={d} wire={d} bytes={d} submitted={d} discarded={d} queue_peak_bytes={d} queue_peak_records={d} sha256={s}\n", .{
                @tagName(@as(Role, @enumFromInt(index))), stats.native_records,   stats.native_operations, stats.typed_records, stats.typed_bytes, stats.control_calls,                      stats.callbacks, stats.wire_frames,
                stats.bytes,                              stats.submitted_frames, stats.discarded_frames,  lane.peak_bytes,     lane.peak_records, std.fmt.bytesToHex(stats.digest, .lower),
            });
            const writer = &self.writers[index];
            std.debug.print("actual-host-capture-consumer: role={s} batch_flushes={d} output_pending={d} native_backlog_observed={d}\n", .{ @tagName(writer.role), writer.batch_flushes, writer.output_used, writer.native_backlog_observed });
        }
    }
    // Invoked only after actual Host joins/destruction, when every producer
    // and this sole UI consumer are excluded. Plain counters are safe here.
    // This diagnostic changes neither failure precedence nor accepted bytes.
    fn finishDiagnostic(self: *const Corpus, roles: native.Roles, failed_role: ?Role, err: anyerror) void {
        self.printTiming();
        std.debug.print("actual-host-capture-final-failure: role={s} original_error={s} first_ui_error={s} budget={d}\n", .{ if (failed_role) |role| @tagName(role) else "ui", @errorName(err), if (self.failure) |first| @errorName(first) else "none", self.budget.bytes });
        inline for (.{ Role.control, Role.worker, Role.render }, 0..) |role, index| {
            const writer = &self.writers[index];
            const lane = &self.lanes[index];
            const collector = roles.get(nativeRole(role));
            std.debug.print("actual-host-capture-final-lane: role={s} grammar_active={any} grammar_sequence={d} grammar_ordinal={d} scalar_failure={s} scalar_head={d} scalar_tail={d} scalar_capacity={d} scalar_sequence={d} scalar_active={any} scalar_point={d} typed_failure={s} typed_published={d} typed_consumed={d} typed_read_ordinal={d} typed_peak_records={d} typed_peak_bytes={d} typed_attempted={d} file_bytes={d} buffered_before={any} buffered_scan={any}\n", .{
                @tagName(role),                                           writer.grammar.active,         writer.grammar.sequence,       writer.grammar.ordinal,
                @tagName(collector.failure.load(.acquire)),               collector.head.load(.acquire), collector.tail.load(.acquire), collector.cells.len,
                collector.sequence,                                       collector.active_operation,    collector.point_ordinal,       @tagName(lane.failure.load(.acquire)),
                lane.published.load(.acquire),                            lane.consumed.load(.acquire),  lane.read_ordinal,             lane.peak_records,
                lane.peak_bytes,                                          lane.attempted,                writer.stats.bytes,            if (writer.before) |value| @as(?u64, value.sequence) else null,
                if (writer.scan) |value| @as(?u8, value.count) else null,
            });
            std.debug.print("actual-host-capture-consumer: role={s} batch_flushes={d} output_pending={d} native_backlog_observed={d} first_io_error={s}\n", .{ @tagName(role), writer.batch_flushes, writer.output_used, writer.native_backlog_observed, if (writer.io_failure) |first| @errorName(first) else "none" });
        }
    }
    fn printTiming(self: *const Corpus) void {
        const window_ns = if (self.timing.first) |first| elapsedNs(first, std.Io.Clock.awake.now(t.io)) else 0;
        std.debug.print("actual-host-capture-ui-timing: turns={d} drain_ns={d} max_turn_ns={d} first_drain_to_report_ns={d} sampled_every=16 sampled_round=0 clocks_per_turn=2 sampled_extra_clocks=12\n", .{ self.timing.turns, self.timing.nanoseconds, self.timing.max_nanoseconds, window_ns });
        for (&self.writers) |*writer| {
            const n = writer.native_timing;
            const v = writer.typed_timing;
            std.debug.print("actual-host-capture-ui-batches: role={s} native_batches={d} native_records={d} native_ns={d} native_max_ns={d} typed_batches={d} typed_records={d} typed_ns={d} typed_max_ns={d}\n", .{ @tagName(writer.role), n.batches, n.records, n.nanoseconds, n.max_nanoseconds, v.batches, v.records, v.nanoseconds, v.max_nanoseconds });
        }
    }
    fn corruptionNegatives(self: *Corpus) !void {
        // All actual Host teardown and joins precede entry. These disposable
        // framing mutants cannot select a native call or touch the original.
        const Mutation = enum { truncated, family, slot_max, sequence_max, ordinal_max };
        inline for (std.meta.tags(Mutation)) |mutation| {
            var directory = t.tmpDir(.{});
            defer directory.cleanup();
            const file = try directory.dir.createFile(t.io, "mutant.bin", .{ .read = true, .exclusive = true });
            var writer_open = true;
            defer if (writer_open) file.close(t.io);
            const expected = self.final[0];
            var offset: u64 = 0;
            const limit = if (mutation != .truncated) expected.bytes else expected.bytes - 1;
            while (offset < limit) {
                const count: usize = @intCast(@min(max_payload, limit - offset));
                const bytes = self.reader.buffer[0..count];
                if (try self.files[0].readPositionalAll(t.io, bytes, offset) != count) return error.HostTruncated;
                try file.writeStreamingAll(t.io, bytes);
                offset += count;
            }
            if (mutation != .truncated) {
                offset = header_bytes;
                var found = false;
                while (offset < expected.bytes) {
                    const buffer = &self.reader.buffer;
                    if (try file.readPositionalAll(t.io, buffer[0..prefix_bytes], offset) != prefix_bytes) return error.HostTruncated;
                    var dec: codec.Decoder = .{ .bytes = buffer[0..prefix_bytes] };
                    var prefix = try dec.get(Prefix);
                    if (prefix.bytes > max_payload) return error.HostFrameBound;
                    const wanted = if (mutation == .family) prefix.kind == .typed else prefix.kind == .native_scan;
                    if (wanted) {
                        const total = prefix_bytes + prefix.bytes + 32;
                        if (try file.readPositionalAll(t.io, buffer[0..total], offset) != total) return error.HostTruncated;
                        if (mutation == .family) {
                            prefix.family = 65535;
                        } else {
                            var pointers: u16 = 0;
                            var vd: ValueReader = .{ .scalar = .{ .bytes = buffer[prefix_bytes .. total - 32] }, .pointer_count = &pointers };
                            var scan = try vd.get(Scan);
                            switch (mutation) {
                                .slot_max => scan.first_slot = std.math.maxInt(u16),
                                .sequence_max => {
                                    scan.sequence = std.math.maxInt(u64);
                                    prefix.ordinal = scan.sequence;
                                },
                                .ordinal_max => scan.ordinal = std.math.maxInt(u64),
                                else => unreachable,
                            }
                            var refs: Pointers = .{};
                            var ve: ValueEncoder = .{ .scalar = .{ .bytes = buffer[prefix_bytes .. total - 32] }, .pointers = &refs };
                            try ve.put(scan);
                            if (ve.scalar.offset != prefix.bytes) return error.HostMutationSize;
                        }
                        var pe: codec.Encoder = .{ .bytes = buffer[0..prefix_bytes] };
                        try pe.put(prefix);
                        @memcpy(buffer[total - 32 .. total], &digest(buffer[0 .. total - 32]));
                        try file.writePositionalAll(t.io, buffer[0..total], offset);
                        found = true;
                        break;
                    }
                    offset += prefix_bytes + prefix.bytes + 32;
                }
                if (!found) return error.HostMissingMutationRecord;
            }
            try file.sync(t.io);
            file.close(t.io);
            writer_open = false;
            const readonly = try directory.dir.openFile(t.io, "mutant.bin", .{});
            defer readonly.close(t.io);
            const wanted_error = switch (mutation) {
                .truncated => error.HostTruncated,
                .family => error.HostFamily,
                .slot_max, .sequence_max, .ordinal_max => error.HostNativeScan,
            };
            try t.expectError(wanted_error, self.reader.preflight(readonly, .control, self.build, self.bank, expected));
        }
    }

    fn copy(self: *Corpus, directory: std.Io.Dir, index: usize) !void {
        const expected = self.final[index];
        const file = try directory.createFile(t.io, names[index], .{ .read = true, .exclusive = true });
        defer file.close(t.io);
        var hash = Sha.init(.{});
        var offset: u64 = 0;
        while (offset < expected.bytes) {
            const size: usize = @intCast(@min(max_payload, expected.bytes - offset));
            const buffer = self.reader.buffer[0..size];
            if (try self.files[index].readPositionalAll(t.io, buffer, offset) != size) return error.HostTruncated;
            hash.update(buffer);
            try file.writeStreamingAll(t.io, buffer);
            offset += size;
        }
        var extra: [1]u8 = undefined;
        if (try self.files[index].readPositionalAll(t.io, &extra, offset) != 0 or !std.mem.eql(u8, &hashValue(hash), &expected.digest)) return error.HostOriginalIdentity;
        try file.sync(t.io);
        _ = try self.reader.preflight(file, @enumFromInt(index), self.build, self.bank, expected);
    }
    fn exportCapture(self: *Corpus, compiled: []const u8) !void {
        const path = std.process.Environ.getPosix(t.environ, "SME_CONTROLLED_HOST_CORPUS_DIR") orelse return;
        if (!std.fs.path.isAbsolute(path)) return error.HostExportAbsoluteRequired;
        var base = try std.Io.Dir.openDirAbsolute(t.io, path, .{ .follow_symlinks = false });
        defer base.close(t.io);
        try base.createDir(t.io, "initial-four-stem-capture", .default_dir);
        var directory = try base.openDir(t.io, "initial-four-stem-capture", .{ .follow_symlinks = false });
        defer directory.close(t.io);
        for (0..3) |i| try self.copy(directory, i);
        const bank_file = try directory.createFile(t.io, "compiled-bank.sme", .{ .read = true, .exclusive = true });
        defer bank_file.close(t.io);
        try bank_file.writeStreamingAll(t.io, compiled);
        try bank_file.sync(t.io);
        var offset: usize = 0;
        var hash = Sha.init(.{});
        while (offset < compiled.len) {
            const n = @min(max_payload, compiled.len - offset);
            const bytes = self.reader.buffer[0..n];
            if (try bank_file.readPositionalAll(t.io, bytes, offset) != n) return error.HostTruncated;
            hash.update(bytes);
            offset += n;
        }
        var extra: [1]u8 = undefined;
        if (try bank_file.readPositionalAll(t.io, &extra, offset) != 0 or !std.mem.eql(u8, &hashValue(hash), &self.bank)) return error.HostOriginalIdentity;
        var stats_bytes: [4096]u8 = undefined;
        var stats_writer = std.Io.Writer.fixed(&stats_bytes);
        try std.json.Stringify.value(self.final, .{}, &stats_writer);
        var text: [8192]u8 = undefined;
        const body = try std.fmt.bufPrint(&text, "{{\"schema\":\"private-actual-host-capture-v1\",\"capture_readback_complete\":true,\"semantic_complete\":false,\"fresh_replay_executed\":false,\"public_admission\":false,\"unresolved\":{d},\"executable_sha256\":\"{s}\",\"bank_sha256\":\"{s}\",\"bank_bytes\":{d},\"role_bytes\":[{d},{d},{d}],\"role_sha256\":[\"{s}\",\"{s}\",\"{s}\"],\"peak_disk_reservation\":{d},\"hashes_authenticate_origin\":false,\"role_stats\":{s}}}\n", .{ unresolved, std.fmt.bytesToHex(self.build, .lower), std.fmt.bytesToHex(self.bank, .lower), compiled.len, self.final[0].bytes, self.final[1].bytes, self.final[2].bytes, std.fmt.bytesToHex(self.final[0].digest, .lower), std.fmt.bytesToHex(self.final[1].digest, .lower), std.fmt.bytesToHex(self.final[2].digest, .lower), self.budget.bytes * 2 + text.len, stats_writer.buffered() });
        // Last file labels a completed capture copy, never replay success. An
        // earlier failure leaves diagnostic partial files without this marker.
        const manifest = try directory.createFile(t.io, "capture-incomplete.json", .{ .read = true, .exclusive = true });
        defer manifest.close(t.io);
        try manifest.writeStreamingAll(t.io, body);
        try manifest.sync(t.io);
        var check: [8192]u8 = undefined;
        if (try manifest.readPositionalAll(t.io, check[0..body.len], 0) != body.len or !std.mem.eql(u8, check[0..body.len], body) or try manifest.readPositionalAll(t.io, &extra, body.len) != 0) return error.HostOriginalIdentity;
    }
};

test "Host role byte and descriptor queues fail closed without replacing retained values" {
    const a = t.allocator;
    const lane = try a.create(Lane);
    defer a.destroy(lane);
    lane.* = .{ .role = .worker };
    for (0..queue_records) |_| lane.push(.worker_event, 0, .{ .ready_acquired = .{ .committed = true } });
    try t.expectEqual(@as(u64, queue_records), lane.published.load(.acquire));
    lane.push(.worker_event, 0, .{ .ready_acquired = .{ .committed = false } });
    try t.expectEqual(Failure.queue_full, lane.failure.load(.acquire));
    try t.expectEqual(@as(u64, queue_records), lane.published.load(.acquire));
    var scratch: [max_payload]u8 = undefined;
    const first = (try lane.pop(&scratch)).?;
    const value = try nativeValue(C.WorkerEvent, first.payload);
    try t.expect(value.ready_acquired.committed);
    lane.* = .{ .role = .worker };
    const full: [max_payload]u8 = @splat(0x5a);
    for (0..queue_bytes / max_payload) |_| lane.pushBytes(.worker_event, 1, &full, &.{});
    try t.expectEqual(Failure.none, lane.failure.load(.acquire));
    lane.pushBytes(.worker_event, 1, &.{0}, &.{});
    try t.expectEqual(Failure.queue_full, lane.failure.load(.acquire));
    const retained = (try lane.pop(&scratch)).?;
    try t.expectEqualSlices(u8, &full, retained.payload);
}

test "Host payload copying rejects borrowed PCM variant and owns exact sample bits" {
    const lane = try t.allocator.create(Lane);
    defer t.allocator.destroy(lane);
    lane.* = .{ .role = .render };
    var samples = [_]f32{ @bitCast(@as(u32, 0x80000000)), 0.25 };
    lane.push(.render_event, 1, .{ .cleanup_pcm = .{ .operation = 1, .epoch = 2, .first_frame = 3, .channels = 2, .samples = &samples } });
    try t.expectEqual(Failure.borrowed_payload, lane.failure.load(.acquire));
    try t.expectEqual(@as(u64, 0), lane.published.load(.acquire));
    lane.* = .{ .role = .render };
    lane.pcm(.discarded_pcm, 1, 2, 3, 2, &samples);
    samples = @splat(9);
    var scratch: [max_payload]u8 = undefined;
    const copied = (try lane.pop(&scratch)).?;
    var actual: [2]f32 = undefined;
    @memcpy(std.mem.asBytes(&actual), copied.payload[@sizeOf(Pcm)..]);
    try t.expectEqual(@as(u32, 0x80000000), @as(u32, @bitCast(actual[0])));
    try t.expectEqual(@as(u32, @bitCast(@as(f32, 0.25))), @as(u32, @bitCast(actual[1])));
}

test "Host private typed decoder rejects unknown native enum table code" {
    var bytes: [2]u8 = undefined;
    std.mem.writeInt(u16, &bytes, 65535, .little);
    var pointers: u16 = 0;
    var reader: ValueReader = .{ .scalar = .{ .bytes = &bytes }, .pointer_count = &pointers };
    try t.expectError(error.HostEnum, reader.validate(stream.WorkerFact));
}

// Pointer labels encode address equality only. A later allocation reusing the
// same address is deliberately indistinguishable here and cannot gain native
// authority: the missing allocation-lifetime obligation keeps fresh closed.
test "Host address reuse labels never admit an allocation lifetime" {
    var refs: Pointers = .{};
    const old = try refs.bind(0x1000);
    const reused_address = try refs.bind(0x1000);
    try t.expectEqual(old, reused_address);
    try t.expect(unresolved & missing_identity_lifetimes != 0);
    try t.expectError(error.HostSemanticFamiliesIncomplete, requireFreshAdmission());
}

test "Host non-RT output batches equal unbuffered complete canonical frames" {
    var directory = t.tmpDir(.{});
    defer directory.cleanup();
    const file = try directory.dir.createFile(t.io, "batch.bin", .{ .read = true, .exclusive = true });
    defer file.close(t.io);
    const reference = try directory.dir.createFile(t.io, "unbuffered.bin", .{ .read = true, .exclusive = true });
    defer reference.close(t.io);
    var budget: Budget = .{};
    const writer = try t.allocator.create(Writer);
    defer t.allocator.destroy(writer);
    writer.* = try Writer.init(file, .control, @splat(1), @splat(2), &budget);
    // Independent direct header encode, then direct writes of each complete
    // canonical frame input. The reference never uses the new output batch.
    var header: [header_bytes]u8 = undefined;
    var enc: codec.Encoder = .{ .bytes = header[0 .. header_bytes - 32] };
    try enc.put(writer.header);
    @memcpy(header[header_bytes - 32 ..], &digest(header[0 .. header_bytes - 32]));
    try reference.writeStreamingAll(t.io, &header);
    var previous = writer.stats.bytes;
    try writer.scalar(.{ .role = .control, .sequence = 1, .operation = 1, .point_ordinal = 1, .kind = .begin, .edge = .before });
    try reference.writeStreamingAll(t.io, writer.buffer[0..@intCast(writer.stats.bytes - previous)]);
    for (0..2048) |index| {
        const value: C.ControlEvent = .{ .ready = .{ .committed = true } };
        previous = writer.stats.bytes;
        try writer.typed(.{ .family = .control_event, .byte_start = 0, .ordinal = index + 1, .operation = 1, .length = @sizeOf(C.ControlEvent) }, std.mem.asBytes(&value));
        try reference.writeStreamingAll(t.io, writer.buffer[0..@intCast(writer.stats.bytes - previous)]);
    }
    previous = writer.stats.bytes;
    try writer.scalar(.{ .role = .control, .sequence = 2, .operation = 1, .point_ordinal = 2, .kind = .end, .edge = .after, .point_count = 2 });
    try reference.writeStreamingAll(t.io, writer.buffer[0..@intCast(writer.stats.bytes - previous)]);
    const lane = try t.allocator.create(Lane);
    defer t.allocator.destroy(lane);
    lane.* = .{ .role = .control };
    var native_storage: native.Storage(1) = .{};
    try native_storage.initInPlace(.control);
    previous = writer.stats.bytes;
    const stats = try writer.finish(lane, &native_storage.collector);
    try reference.writeStreamingAll(t.io, writer.buffer[0..@intCast(writer.stats.bytes - previous)]);
    try reference.sync(t.io);
    try t.expect(writer.batch_flushes >= 3);
    try t.expectEqual(@as(usize, 0), writer.output_used);
    var actual: [output_batch_bytes]u8 = undefined;
    var expected: [output_batch_bytes]u8 = undefined;
    var offset: u64 = 0;
    while (offset < stats.bytes) {
        const count: usize = @intCast(@min(actual.len, stats.bytes - offset));
        if (try file.readPositionalAll(t.io, actual[0..count], offset) != count or try reference.readPositionalAll(t.io, expected[0..count], offset) != count) return error.HostTruncated;
        try t.expectEqualSlices(u8, expected[0..count], actual[0..count]);
        offset += count;
    }
    var extra: [1]u8 = undefined;
    try t.expectEqual(@as(usize, 0), try file.readPositionalAll(t.io, &extra, stats.bytes));
    try t.expectEqual(@as(usize, 0), try reference.readPositionalAll(t.io, &extra, stats.bytes));
    const reader = try t.allocator.create(Reader);
    defer t.allocator.destroy(reader);
    _ = try reader.preflight(file, .control, @splat(1), @splat(2), stats);
    _ = try reader.preflight(reference, .control, @splat(1), @splat(2), stats);
}

test "Host buffered write failure is sticky and budget failure does not reserve bytes" {
    var directory = t.tmpDir(.{});
    defer directory.cleanup();
    const created = try directory.dir.createFile(t.io, "readonly.bin", .{ .exclusive = true });
    created.close(t.io);
    const file = try directory.dir.openFile(t.io, "readonly.bin", .{ .mode = .read_only });
    defer file.close(t.io);
    var budget: Budget = .{};
    const writer = try t.allocator.create(Writer);
    defer t.allocator.destroy(writer);
    writer.* = try Writer.init(file, .control, @splat(1), @splat(2), &budget);
    const before = writer.stats;
    const saved_budget = budget.bytes;
    budget.bytes = file_limit;
    try t.expectError(error.HostCorpusBound, writer.write(&.{0}));
    try t.expectEqualDeep(before, writer.stats);
    try t.expectEqual(@as(u64, file_limit), budget.bytes);
    budget.bytes = saved_budget;
    const bytes: [output_batch_bytes]u8 = @splat(0xA5);
    const first = if (writer.write(&bytes)) |_| return error.ExpectedWriteFailure else |err| err;
    try t.expectEqual(first, writer.io_failure.?);
    const rejected_budget = budget.bytes;
    try t.expectError(first, writer.write(&.{1}));
    try t.expectError(first, writer.flushOutput());
    try t.expectEqual(rejected_budget, budget.bytes);
    try t.expect(!writer.sealed and writer.batch_flushes == 0);
    var extra: [1]u8 = undefined;
    try t.expectEqual(@as(usize, 0), try file.readPositionalAll(t.io, &extra, 0));
}

// Frozen r3 consumer reference, used only by these byte-equivalence tests.
const LegacyPointers = struct {
    addresses: [64]usize = undefined,
    count: u16 = 0,
    fn bind(self: *LegacyPointers, address: usize) !u16 {
        if (address == 0) return error.HostPointerIdentity;
        for (self.addresses[0..self.count], 0..) |previous, i| if (previous == address) return @intCast(i + 1);
        if (self.count == self.addresses.len) return error.HostPointerBound;
        self.addresses[self.count] = address;
        self.count += 1;
        return self.count;
    }
    /// Commit the actual copied correspondence before any fallible encoding.
    fn retain(self: *LegacyPointers, value: anytype) !void {
        const T = @TypeOf(value);
        switch (@typeInfo(T)) {
            .pointer => |p| switch (p.size) {
                .one => {
                    _ = try self.bind(@intFromPtr(value));
                },
                .slice => if (value.len != 0) return error.HostBorrowedPayload,
                else => @compileError("Host pointer kind"),
            },
            .optional => if (value) |v| try self.retain(v),
            .error_union => if (value) |v| try self.retain(v) else |_| {},
            .@"struct" => |s| inline for (s.fields) |field| try self.retain(@field(value, field.name)),
            .@"union" => |u| {
                const tag = std.meta.activeTag(value);
                inline for (u.fields) |field| if (std.mem.eql(u8, @tagName(tag), field.name)) try self.retain(@field(value, field.name));
            },
            .array => for (value) |v| try self.retain(v),
            .int, .bool, .float, .@"enum", .error_set, .void => {},
            else => @compileError("Host pointer traversal type"),
        }
    }
};
const LegacyValueEncoder = struct {
    scalar: codec.Encoder,
    pointers: *LegacyPointers,
    fn name(self: *LegacyValueEncoder, value: []const u8) !void {
        if (value.len > 96) return error.HostErrorNameBound;
        try self.scalar.put(@as(u8, @intCast(value.len)));
        for (value) |byte| try self.scalar.put(byte);
    }
    fn put(self: *LegacyValueEncoder, value: anytype) !void {
        const T = @TypeOf(value);
        if (T == native.Role) {
            try self.scalar.put(wireRole(value));
            return;
        }
        switch (@typeInfo(T)) {
            .int => try self.scalar.put(@as(integerType(T), value)),
            .bool => try self.scalar.put(value),
            .float => |v| try self.scalar.put(@as(std.meta.Int(.unsigned, v.bits), @bitCast(value))),
            .@"enum" => |e| {
                if (!e.is_exhaustive) {
                    try self.put(@intFromEnum(value));
                    return;
                }
                inline for (e.fields, 0..) |field, i| if (@intFromEnum(value) == field.value) {
                    try self.scalar.put(@as(u16, i + 1));
                    return;
                };
                return error.HostEnum;
            },
            .array => for (value) |v| try self.put(v),
            .@"struct" => |s| inline for (s.fields) |field| {
                if (comptime ordinalField(T, field.name)) {
                    if (field.type != u32) @compileError("native error field changed");
                    try self.name(try nativeErrorName(@field(value, field.name)));
                } else try self.put(@field(value, field.name));
            },
            .optional => {
                try self.scalar.put(value != null);
                if (value) |v| try self.put(v);
            },
            .@"union" => |u| {
                const tag = std.meta.activeTag(value);
                try self.put(tag);
                inline for (u.fields) |field| if (std.mem.eql(u8, @tagName(tag), field.name)) try self.put(@field(value, field.name));
            },
            .error_set => try self.name(@errorName(value)),
            .error_union => if (value) |v| {
                try self.scalar.put(true);
                try self.put(v);
            } else |err| {
                try self.scalar.put(false);
                try self.name(@errorName(err));
            },
            .pointer => |p| switch (p.size) {
                .one => try self.scalar.put(try self.pointers.bind(@intFromPtr(value))),
                .slice => {
                    if (value.len != 0) return error.HostBorrowedPayload;
                    try self.scalar.put(@as(u32, 0));
                },
                else => @compileError("Host noncanonical pointer"),
            },
            .void => {},
            else => @compileError("Host noncanonical native type: " ++ @typeName(T)),
        }
    }
};

fn expectLegacyBytes(value: anytype) !void {
    var current: Pointers = .{};
    var original: LegacyPointers = .{};
    try current.retain(value);
    try original.retain(value);
    var actual: [max_payload]u8 = undefined;
    var expected: [max_payload]u8 = undefined;
    var enc: ValueEncoder = .{ .scalar = .{ .bytes = &actual }, .pointers = &current };
    var reference: LegacyValueEncoder = .{ .scalar = .{ .bytes = &expected }, .pointers = &original };
    try enc.put(value);
    try reference.put(value);
    try t.expectEqualSlices(u8, expected[0..reference.scalar.offset], actual[0..enc.scalar.offset]);
    try t.expectEqual(current.count, original.count);
    try t.expectEqualSlices(usize, original.addresses[0..original.count], current.addresses[0..current.count]);
    var refs: u16 = 0;
    var reader: ValueReader = .{ .scalar = .{ .bytes = actual[0..enc.scalar.offset] }, .pointer_count = &refs };
    try reader.validate(@TypeOf(value));
    try reader.scalar.finish();
    try t.expectEqual(current.count, refs);
}

test "Host consumer dispatch preserves all native Site and sparse enum bytes" {
    inline for (std.meta.tags(native.Site)) |site| {
        try expectLegacyBytes(native.Record{ .role = .render, .sequence = 5, .operation = 2, .point_ordinal = 3, .kind = .point, .site = site, .edge = .after, .index = 7, .generation = 9, .value = 11 });
    }
    const Sparse = enum(u16) { high = 65000, low = 3, middle = 900 };
    inline for (std.meta.tags(Sparse), 0..) |value, index| {
        try expectLegacyBytes(value);
        var bytes: [2]u8 = undefined;
        var refs: Pointers = .{};
        var enc: ValueEncoder = .{ .scalar = .{ .bytes = &bytes }, .pointers = &refs };
        try enc.put(value);
        try t.expectEqual(@as(u16, index + 1), std.mem.readInt(u16, &bytes, .little));
        var count: u16 = 0;
        var reader: ValueReader = .{ .scalar = .{ .bytes = &bytes }, .pointer_count = &count };
        try t.expectEqual(value, try reader.get(Sparse));
    }
    inline for (.{ @as(u16, 0), @as(u16, 4), @as(u16, 65535) }) |bad| {
        var bytes: [2]u8 = undefined;
        std.mem.writeInt(u16, &bytes, bad, .little);
        var count: u16 = 0;
        var reader: ValueReader = .{ .scalar = .{ .bytes = &bytes }, .pointer_count = &count };
        try t.expectError(error.HostEnum, reader.get(Sparse));
    }
    const Id = enum(u64) { initial = 3, _ };
    try expectLegacyBytes(@as(Id, @enumFromInt(123456789)));
    inline for (std.meta.tags(native.Role)) |role| try expectLegacyBytes(role);
}

test "Host consumer dispatch preserves nested unions options pointers and named errors" {
    const Inner = union(enum) { absent, number: u64, flag: bool };
    const Value = union(enum) {
        empty,
        nested: struct {
            choice: ?Inner,
            first: *const u32,
            repeated: ?*const u32,
            second: *const u32,
            empty_slice: []const u8,
            result: error{ First, Second }!u16,
            native_error: ?anyerror,
            error_code: u32,
            samples: [2]f32,
        },
    };
    const first: u32 = 1;
    const second: u32 = 2;
    try expectLegacyBytes(@as(Value, .empty));
    for ([_]?Inner{ null, .absent, .{ .number = std.math.maxInt(u64) }, .{ .flag = true } }, 0..) |choice, index| {
        const value: Value = .{ .nested = .{
            .choice = choice,
            .first = &first,
            .repeated = if (index % 2 == 0) &first else null,
            .second = &second,
            .empty_slice = &.{},
            .result = if (index % 2 == 0) @as(u16, 7) else error.Second,
            .native_error = if (index % 2 == 0) null else error.First,
            .error_code = if (index % 2 == 0) 0 else @intFromError(error.WorkerBusy),
            .samples = .{ @bitCast(@as(u32, 0x80000000)), @bitCast(@as(u32, 0x7fc01234)) },
        } };
        try expectLegacyBytes(value);
    }
    var bytes: [1]u8 = .{1};
    var current: Pointers = .{};
    var original: LegacyPointers = .{};
    try t.expectError(error.HostBorrowedPayload, current.retain(@as([]const u8, &bytes)));
    try t.expectError(error.HostBorrowedPayload, original.retain(@as([]const u8, &bytes)));
    try t.expect(!needsPointerRetain(native.Record));
    try t.expect(!needsPointerRetain(rt.owned_render_facts.SpanBegin));
    try t.expect(needsPointerRetain(Value));
    const scalar: Inner = .{ .number = 42 };
    var output: [32]u8 = undefined;
    var enc: ValueEncoder = .{ .scalar = .{ .bytes = &output }, .pointers = &current };
    try enc.put(scalar);
    var refs: u16 = 0;
    var dec: ValueReader = .{ .scalar = .{ .bytes = output[0..enc.scalar.offset] }, .pointer_count = &refs };
    try t.expectEqualDeep(scalar, try dec.get(Inner));
    try dec.scalar.finish();
}

//! Experimental bounded byte/order transport, NOT a public recording profile.
//! Hashes detect byte corruption; they authenticate neither producers nor facts.
//! Payload references are opaque and can precede or follow their order records.
//! A complete terminal closes this transport only. Semantic acceptance and the
//! durable publisher's acknowledgement are separate, external obligations.
const std = @import("std");
pub const order = @import("sme-capture-order");
const Sha256 = std.crypto.hash.sha2.Sha256;
pub const publication_enabled = false;
pub const magic = "SMESTP01";
pub const wire_version: u16 = 1;
pub const header_size: usize = 192;
pub const frame_overhead: usize = 80;
pub const hard_max_frame: u32 = 65536;
pub const record_size: usize = 72;
pub const binding_size: usize = 52;
pub const terminal_size: usize = 88;
pub const Hash = [32]u8;
pub const Identity = [16]u8;
pub const Status = enum(u8) { complete = 1, incomplete = 2 };
pub const PayloadTag = enum(u8) { operation = 1, schedule = 2, raw_worker_fact = 3, pcm = 4 };
const FrameTag = enum(u8) { order_record = 1, payload = 2, terminal = 3 };

/// All counts include the header and terminal where applicable. No allocator
/// exists in this module. The reader probes at most ONE additional byte for EOF.
pub const Limits = struct {
    max_bytes: u64,
    max_frames: u64,
    max_records: u64,
    max_frame_bytes: u32,
    fn valid(self: Limits) bool {
        return self.max_bytes >= header_size + frame_overhead + terminal_size and
            self.max_bytes < std.math.maxInt(u64) and self.max_frames != 0 and
            self.max_records <= self.max_frames and self.max_frame_bytes >= frame_overhead + terminal_size and
            self.max_frame_bytes <= hard_max_frame;
    }
    fn within(self: Limits, cap: Limits) bool {
        return self.max_bytes <= cap.max_bytes and self.max_frames <= cap.max_frames and
            self.max_records <= cap.max_records and self.max_frame_bytes <= cap.max_frame_bytes;
    }
};
pub const Header = struct {
    contract_version: u32,
    bank_hash: Hash,
    source_hash: Hash,
    build_hash: Hash,
    limits: Limits,
    /// Array order is control, render, worker. Nonzero, pairwise-distinct opaque
    /// capture identities supplied by the host. These are NOT authentication.
    roles: [3]Identity,
    fn valid(self: Header) bool {
        if (!self.limits.valid()) return false;
        for (self.roles, 0..) |id, i| {
            if (std.mem.allEqual(u8, &id, 0)) return false;
            for (self.roles[0..i]) |previous| if (std.mem.eql(u8, &id, &previous)) return false;
        }
        return true;
    }
};
/// Callbacks may make short progress. Zero means EOF for Source, failure for
/// Sink. They must never report more bytes than the provided slice. No callback
/// is invoked from a producer/audio thread by this codec itself.
pub const Source = struct { context: *anyopaque, read: *const fn (*anyopaque, []u8) anyerror!usize };
pub const Sink = struct { context: *anyopaque, write: *const fn (*anyopaque, []const u8) anyerror!usize };
pub const Payload = struct {
    tag: PayloadTag,
    role_identity: Identity,
    endpoint: order.EndpointReceipt,
    /// Borrowed from the caller's decoder scratch until the next next() call.
    bytes: []const u8,
};
pub const Terminal = struct {
    status: Status,
    bytes: u64,
    frames: u64,
    records: u64,
    payloads: u64,
    role_sequences: [3]u64,
    role_operations: [3]u64,
};
pub const Event = union(enum) { record: order.Record, payload: Payload, terminal: Terminal };

const Lane = struct {
    sequence: u64 = 0,
    operation: u64 = 0,
    ordinal: u64 = 0,
    active: bool = false,
    fn accept(self: *Lane, r: order.Record) !void {
        // V1 remains frozen when the private observer namespace grows.
        if (r.site) |site| switch (site) {
            .service_slot_guard_open, .service_slot_guard_close,
            .service_slot_guard_render_claim, .service_slot_guard_render_release,
            .runtime_readiness_outer_before, .runtime_readiness_outer_after,
            .runtime_load_state_read, .runtime_load_state_publish, .runtime_load_state_claim,
            .runtime_worker_service_read, .runtime_worker_service_publish => return error.InvalidSite,
            else => {},
        };
        if (r.sequence != try increment(self.sequence)) return error.OrderSequence;
        switch (r.kind) {
            .begin => {
                if (self.active or r.operation != try increment(self.operation) or r.point_ordinal != 1 or r.edge != .before) return error.OrderOperation;
                if (r.site != null or r.value != null or r.index != 0 or r.generation != 0 or r.point_count != 0 or r.result_code != 0) return error.RecordShape;
                self.operation = r.operation;
                self.active = true;
            },
            .point, .end => {
                if (!self.active or r.operation != self.operation or r.point_ordinal != try increment(self.ordinal)) return error.OrderOperation;
                if (r.kind == .point) {
                    if (r.site == null or r.point_count != 0 or r.result_code != 0) return error.RecordShape;
                } else {
                    if (r.edge != .after or r.site != null or r.value != null or r.index != 0 or r.generation != 0 or r.point_count != r.point_ordinal) return error.EndSeal;
                    self.active = false;
                }
            },
        }
        self.sequence = r.sequence;
        self.ordinal = r.point_ordinal;
    }
};
const State = struct {
    bytes: u64 = header_size,
    frames: u64 = 0,
    records: u64 = 0,
    payloads: u64 = 0,
    chain: Hash,
    lanes: [3]Lane = .{ .{}, .{}, .{} },
    fn terminal(self: State, status: Status, frame_bytes: usize) !Terminal {
        if (status == .complete) for (self.lanes) |lane| {
            if (lane.active) return error.UnsealedOperation;
        };
        var out: Terminal = .{
            .status = status, .bytes = try add(self.bytes, frame_bytes), .frames = try increment(self.frames),
            .records = self.records, .payloads = self.payloads,
            .role_sequences = undefined, .role_operations = undefined,
        };
        for (self.lanes, 0..) |lane, i| {
            out.role_sequences[i] = lane.sequence;
            out.role_operations[i] = lane.operation;
        }
        return out;
    }
    fn room(self: State, limits: Limits, size: usize) !void {
        if (size > limits.max_frame_bytes) return error.FrameLimit;
        if (self.frames >= limits.max_frames) return error.FrameCountLimit;
        if (try add(self.bytes, size) > limits.max_bytes) return error.ByteLimit;
    }
};
fn add(a: u64, b: u64) !u64 { return std.math.add(u64, a, b) catch error.CounterOverflow; }
fn increment(a: u64) !u64 { return add(a, 1); }
fn roleIndex(role: order.Role) usize { return switch (role) { .control => 0, .render => 1, .worker => 2 }; }
fn roleCode(role: order.Role) u8 { return @intCast(roleIndex(role)); }
fn readRole(code: u8) !order.Role { return switch (code) { 0 => .control, 1 => .render, 2 => .worker, else => error.InvalidRole }; }
fn kindCode(kind: order.Kind) u8 { return switch (kind) { .begin => 0, .point => 1, .end => 2 }; }
fn readKind(code: u8) !order.Kind { return switch (code) { 0 => .begin, 1 => .point, 2 => .end, else => error.InvalidKind }; }
fn edgeCode(edge: order.Edge) u8 { return switch (edge) { .before => 0, .after => 1 }; }
fn readEdge(code: u8) !order.Edge { return switch (code) { 0 => .before, 1 => .after, else => error.InvalidEdge }; }
fn hash(bytes: []const u8) Hash { var result: Hash = undefined; Sha256.hash(bytes, &result, .{}); return result; }

const Put = struct {
    bytes: []u8,
    pos: usize = 0,
    fn int(self: *Put, comptime T: type, value: T) void {
        std.mem.writeInt(T, self.bytes[self.pos..][0..@sizeOf(T)], value, .little);
        self.pos += @sizeOf(T);
    }
    fn raw(self: *Put, value: []const u8) void { @memcpy(self.bytes[self.pos..][0..value.len], value); self.pos += value.len; }
};
const Get = struct {
    bytes: []const u8,
    pos: usize = 0,
    fn int(self: *Get, comptime T: type) T {
        const value = std.mem.readInt(T, self.bytes[self.pos..][0..@sizeOf(T)], .little);
        self.pos += @sizeOf(T);
        return value;
    }
    fn array(self: *Get, comptime n: usize) [n]u8 { const value = self.bytes[self.pos..][0..n].*; self.pos += n; return value; }
    fn zero(self: *Get, comptime T: type) !void { if (self.int(T) != 0) return error.ReservedBits; }
};
fn encodeHeader(h: Header, bytes: []u8) void {
    var w: Put = .{ .bytes = bytes };
    w.raw(magic); w.int(u16, wire_version); w.int(u16, header_size); w.int(u32, h.contract_version);
    w.raw(&h.bank_hash); w.raw(&h.source_hash); w.raw(&h.build_hash);
    w.int(u64, h.limits.max_bytes); w.int(u64, h.limits.max_frames); w.int(u64, h.limits.max_records); w.int(u32, h.limits.max_frame_bytes);
    for (h.roles) |id| w.raw(&id);
    w.int(u32, 0);
}
fn decodeHeader(bytes: []const u8) !Header {
    var r: Get = .{ .bytes = bytes };
    if (!std.mem.eql(u8, &r.array(8), magic)) return error.BadMagic;
    if (r.int(u16) != wire_version or r.int(u16) != header_size) return error.UnsupportedVersion;
    const h: Header = .{
        .contract_version = r.int(u32), .bank_hash = r.array(32), .source_hash = r.array(32), .build_hash = r.array(32),
        .limits = .{ .max_bytes = r.int(u64), .max_frames = r.int(u64), .max_records = r.int(u64), .max_frame_bytes = r.int(u32) },
        .roles = .{ r.array(16), r.array(16), r.array(16) },
    };
    try r.zero(u32);
    if (!h.valid()) return error.InvalidHeader;
    return h;
}
fn encodeRecord(record: order.Record, bytes: []u8) void {
    var w: Put = .{ .bytes = bytes };
    w.int(u8, roleCode(record.role)); w.int(u8, kindCode(record.kind)); w.int(u8, edgeCode(record.edge));
    w.int(u8, @intFromBool(record.site != null)); w.int(u8, if (record.site) |site| @intFromEnum(site) else 0);
    w.int(u8, @intFromBool(record.value != null)); w.int(u16, 0);
    w.int(u64, record.sequence); w.int(u64, record.operation); w.int(u64, record.point_ordinal);
    w.int(u64, record.index); w.int(u64, record.generation); w.int(u64, record.value orelse 0); w.int(u64, record.point_count);
    w.int(u32, record.result_code); w.int(u32, 0);
}
fn decodeRecord(bytes: []const u8) !order.Record {
    if (bytes.len != record_size) return error.RecordLength;
    var r: Get = .{ .bytes = bytes };
    var out: order.Record = .{ .role = try readRole(r.int(u8)), .kind = try readKind(r.int(u8)), .edge = try readEdge(r.int(u8)), .sequence = 0, .operation = 0, .point_ordinal = 0 };
    const has_site = r.int(u8); const site = r.int(u8); const has_value = r.int(u8);
    if (has_site > 1 or has_value > 1 or (has_site == 0 and site != 0)) return error.RecordShape;
    if (has_site == 1) out.site = std.enums.fromInt(order.Site, site) orelse return error.InvalidSite;
    try r.zero(u16);
    out.sequence = r.int(u64); out.operation = r.int(u64); out.point_ordinal = r.int(u64);
    out.index = r.int(u64); out.generation = r.int(u64);
    const value = r.int(u64);
    if (has_value == 1) out.value = value else if (value != 0) return error.RecordShape;
    out.point_count = r.int(u64); out.result_code = r.int(u32); try r.zero(u32);
    return out;
}
fn validateEndpoint(endpoint: order.EndpointReceipt) !void {
    if (endpoint.sequence == 0 or endpoint.operation == 0 or endpoint.point_ordinal == 0) return error.EndpointShape;
    switch (endpoint.kind) {
        .begin => if (endpoint.point_ordinal != 1 or endpoint.result_code != 0) return error.EndpointShape,
        .end => if (endpoint.point_ordinal < 2) return error.EndpointShape,
        .point => return error.EndpointShape,
    }
}
fn encodePayload(tag: PayloadTag, endpoint: order.EndpointReceipt, id: Identity, bytes: []const u8, out: []u8) void {
    var w: Put = .{ .bytes = out };
    w.int(u8, @intFromEnum(tag)); w.int(u8, roleCode(endpoint.role)); w.int(u8, kindCode(endpoint.kind)); w.int(u8, 0); w.raw(&id);
    w.int(u64, endpoint.operation); w.int(u64, endpoint.sequence); w.int(u64, endpoint.point_ordinal);
    w.int(u32, endpoint.result_code); w.int(u32, @intCast(bytes.len)); w.raw(bytes);
}
fn decodePayload(bytes: []const u8, header: Header) !Payload {
    if (bytes.len < binding_size) return error.PayloadLength;
    var r: Get = .{ .bytes = bytes };
    const tag = std.enums.fromInt(PayloadTag, r.int(u8)) orelse return error.InvalidPayloadTag;
    const role = try readRole(r.int(u8)); const kind = try readKind(r.int(u8)); try r.zero(u8);
    const id = r.array(16);
    if (!std.mem.eql(u8, &id, &header.roles[roleIndex(role)])) return error.RoleIdentityMismatch;
    const endpoint: order.EndpointReceipt = .{ .role = role, .kind = kind, .operation = r.int(u64), .sequence = r.int(u64), .point_ordinal = r.int(u64), .result_code = r.int(u32) };
    if (r.int(u32) != bytes.len - binding_size) return error.PayloadLength;
    try validateEndpoint(endpoint);
    return .{ .tag = tag, .endpoint = endpoint, .role_identity = id, .bytes = bytes[binding_size..] };
}
fn encodeTerminal(t: Terminal, bytes: []u8) void {
    var w: Put = .{ .bytes = bytes };
    w.int(u8, @intFromEnum(t.status)); w.int(u8, 0); w.int(u16, 0); w.int(u32, 0);
    w.int(u64, t.bytes); w.int(u64, t.frames); w.int(u64, t.records); w.int(u64, t.payloads);
    for (0..3) |i| { w.int(u64, t.role_sequences[i]); w.int(u64, t.role_operations[i]); }
}
fn decodeTerminal(bytes: []const u8) !Terminal {
    if (bytes.len != terminal_size) return error.TerminalLength;
    var r: Get = .{ .bytes = bytes };
    const status = std.enums.fromInt(Status, r.int(u8)) orelse return error.InvalidStatus;
    try r.zero(u8); try r.zero(u16); try r.zero(u32);
    var t: Terminal = .{ .status = status, .bytes = r.int(u64), .frames = r.int(u64), .records = r.int(u64), .payloads = r.int(u64), .role_sequences = undefined, .role_operations = undefined };
    for (0..3) |i| { t.role_sequences[i] = r.int(u64); t.role_operations[i] = r.int(u64); }
    return t;
}

pub const Encoder = struct {
    header: Header,
    sink: Sink,
    scratch: []u8,
    state: State,
    failure: ?anyerror = null,
    finished: bool = false,
    /// Caller must keep scratch exclusive to this encoder and disjoint from
    /// payload input and callback storage. Keep header/sink immutable while used.
    pub fn init(header: Header, sink: Sink, scratch: []u8) !Encoder {
        if (!header.valid()) return error.InvalidHeader;
        if (scratch.len < header_size or scratch.len < header.limits.max_frame_bytes) return error.ScratchTooSmall;
        encodeHeader(header, scratch[0..header_size]);
        var self: Encoder = .{ .header = header, .sink = sink, .scratch = scratch, .state = .{ .chain = hash(scratch[0..header_size]) } };
        try self.writeAll(scratch[0..header_size]);
        return self;
    }
    fn ready(self: *Encoder) !void {
        if (self.failure) |err| return err;
        if (self.finished) return error.AlreadyFinished;
    }
    fn writeAll(self: *Encoder, bytes: []const u8) !void {
        var pos: usize = 0;
        while (pos < bytes.len) {
            const n = try self.sink.write(self.sink.context, bytes[pos..]);
            if (n == 0 or n > bytes.len - pos) return error.InvalidWrite;
            pos += n;
        }
    }
    fn frame(self: *Encoder, tag: FrameTag, body_len: usize) !void {
        const size = frame_overhead + body_len;
        try self.state.room(self.header.limits, size);
        var w: Put = .{ .bytes = self.scratch[0..48] };
        w.int(u32, @intCast(body_len)); w.int(u8, @intFromEnum(tag)); w.int(u8, 0); w.int(u16, 0);
        w.int(u64, try increment(self.state.frames)); w.raw(&self.state.chain);
        const digest = hash(self.scratch[0 .. size - 32]);
        @memcpy(self.scratch[size - 32 .. size], &digest);
        // A failing callback can have written ALL bytes; its failure still wins.
        try self.writeAll(self.scratch[0..size]);
        self.state.chain = digest;
        self.state.bytes += @intCast(size);
        self.state.frames += 1;
    }
    pub fn writeRecord(self: *Encoder, record: order.Record) !void {
        try self.ready();
        errdefer |err| self.failure = err;
        if (self.state.records >= self.header.limits.max_records) return error.RecordLimit;
        var lane = self.state.lanes[roleIndex(record.role)];
        try lane.accept(record);
        encodeRecord(record, self.scratch[48..][0..record_size]);
        try self.frame(.order_record, record_size);
        self.state.lanes[roleIndex(record.role)] = lane;
        self.state.records += 1;
    }
    /// Supply a receipt copied at the actual producer boundary. Codec validates
    /// only shape/identity, never historical existence, semantic correspondence,
    /// payload schema, causal order, duplicate bindings, or required coverage.
    pub fn writePayload(self: *Encoder, tag: PayloadTag, endpoint: order.EndpointReceipt, bytes: []const u8) !void {
        try self.ready();
        errdefer |err| self.failure = err;
        try validateEndpoint(endpoint);
        if (bytes.len > self.header.limits.max_frame_bytes - frame_overhead - binding_size) return error.FrameLimit;
        encodePayload(tag, endpoint, self.header.roles[roleIndex(endpoint.role)], bytes, self.scratch[48..][0 .. binding_size + bytes.len]);
        try self.frame(.payload, binding_size + bytes.len);
        self.state.payloads += 1;
    }
    /// Success means the callback accepted every byte, NOT durable export_ack.
    /// Incomplete may seal a valid prefix with open operations after capture loss.
    pub fn finish(self: *Encoder, status: Status) !Terminal {
        try self.ready();
        errdefer |err| self.failure = err;
        const terminal = try self.state.terminal(status, frame_overhead + terminal_size);
        encodeTerminal(terminal, self.scratch[48..][0..terminal_size]);
        try self.frame(.terminal, terminal_size);
        self.finished = true;
        return terminal;
    }
};

pub const Decoder = struct {
    header: Header,
    source: Source,
    scratch: []u8,
    state: State,
    failure: ?anyerror = null,
    finished: bool = false,
    pub fn init(source: Source, scratch: []u8, cap: Limits) !Decoder {
        if (!cap.valid()) return error.InvalidLimits;
        if (scratch.len < header_size) return error.ScratchTooSmall;
        try readExact(source, scratch[0..header_size]);
        const header = try decodeHeader(scratch[0..header_size]);
        if (!header.limits.within(cap)) return error.LimitsExceeded;
        if (scratch.len < header.limits.max_frame_bytes) return error.ScratchTooSmall;
        return .{ .header = header, .source = source, .scratch = scratch, .state = .{ .chain = hash(scratch[0..header_size]) } };
    }
    fn readExact(source: Source, bytes: []u8) !void {
        var pos: usize = 0;
        while (pos < bytes.len) {
            const n = try source.read(source.context, bytes[pos..]);
            if (n == 0) return error.Truncated;
            if (n > bytes.len - pos) return error.InvalidRead;
            pos += n;
        }
    }
    pub fn next(self: *Decoder) !?Event {
        if (self.failure) |err| return err;
        if (self.finished) return null;
        errdefer |err| self.failure = err;
        // Check room before even reading the fixed prefix. A claimed body size
        // is checked before reading/hashing it; work never follows an unbounded
        // length, count, allocation, or stream history.
        try self.state.room(self.header.limits, frame_overhead);
        try readExact(self.source, self.scratch[0..48]);
        var r: Get = .{ .bytes = self.scratch[0..48] };
        const body_len: usize = r.int(u32);
        if (body_len > self.header.limits.max_frame_bytes - frame_overhead) return error.FrameLimit;
        const size = frame_overhead + body_len;
        try self.state.room(self.header.limits, size);
        const tag = std.enums.fromInt(FrameTag, r.int(u8)) orelse return error.InvalidFrameTag;
        try r.zero(u8); try r.zero(u16);
        if (r.int(u64) != try increment(self.state.frames)) return error.FrameSequence;
        if (!std.mem.eql(u8, &r.array(32), &self.state.chain)) return error.ChainMismatch;
        try readExact(self.source, self.scratch[48..size]);
        const digest = hash(self.scratch[0 .. size - 32]);
        if (!std.mem.eql(u8, &digest, self.scratch[size - 32 .. size])) return error.HashMismatch;
        const body = self.scratch[48 .. size - 32];
        const event: Event = switch (tag) {
            .order_record => blk: {
                if (self.state.records >= self.header.limits.max_records) return error.RecordLimit;
                const record = try decodeRecord(body);
                var lane = self.state.lanes[roleIndex(record.role)];
                try lane.accept(record);
                self.state.lanes[roleIndex(record.role)] = lane;
                self.state.records += 1;
                break :blk .{ .record = record };
            },
            .payload => blk: {
                const payload = try decodePayload(body, self.header);
                self.state.payloads += 1;
                break :blk .{ .payload = payload };
            },
            .terminal => blk: {
                const terminal = try decodeTerminal(body);
                const expected = try self.state.terminal(terminal.status, size);
                if (!std.meta.eql(expected, terminal)) return error.TerminalCounts;
                // EOF is verified BEFORE reporting terminal. This single-byte
                // probe can consume at most max_bytes + 1 total source bytes.
                var probe: [1]u8 = undefined;
                const n = try self.source.read(self.source.context, &probe);
                if (n > 1) return error.InvalidRead;
                if (n != 0) return error.TrailingBytes;
                self.finished = true;
                break :blk .{ .terminal = terminal };
            },
        };
        self.state.bytes += @intCast(size);
        self.state.frames += 1;
        self.state.chain = digest;
        return event;
    }
};

// Fixed caller-owned IO used by the tests. No filesystem, allocator, host IO,
// framework transport, or unbounded retention is needed to exercise the codec.
const TestBuffer = struct {
    bytes: []u8,
    used: usize = 0,
    pos: usize = 0,
    chunk: usize = 17,
    calls: usize = 0,
    write_fault: enum { none, zero, overreport, before, halfway, after_all } = .none,
    read_fault: enum { none, overreport, before } = .none,
    fn sink(self: *TestBuffer) Sink { return .{ .context = self, .write = write }; }
    fn source(self: *TestBuffer) Source { return .{ .context = self, .read = read }; }
    fn write(context: *anyopaque, bytes: []const u8) !usize {
        const self: *TestBuffer = @ptrCast(@alignCast(context));
        self.calls += 1;
        switch (self.write_fault) {
            .zero => return 0,
            .overreport => return bytes.len + 1,
            .before => return error.TestWriteFailure,
            else => {},
        }
        const size = switch (self.write_fault) {
            .halfway => bytes.len / 2,
            .after_all => bytes.len,
            else => @min(bytes.len, self.chunk),
        };
        if (size > self.bytes.len - self.used) return error.TestBufferFull;
        @memcpy(self.bytes[self.used..][0..size], bytes[0..size]);
        self.used += size;
        if (self.write_fault == .halfway or self.write_fault == .after_all) return error.TestWriteFailure;
        return size;
    }
    fn read(context: *anyopaque, bytes: []u8) !usize {
        const self: *TestBuffer = @ptrCast(@alignCast(context));
        self.calls += 1;
        switch (self.read_fault) {
            .overreport => return bytes.len + 1,
            .before => return error.TestReadFailure,
            else => {},
        }
        const size = @min(@min(bytes.len, self.chunk), self.used - self.pos);
        @memcpy(bytes[0..size], self.bytes[self.pos..][0..size]);
        self.pos += size;
        return size;
    }
};
fn testHeader() Header {
    return .{
        .contract_version = 0x04030201,
        .bank_hash = @splat(0x11), .source_hash = @splat(0x22), .build_hash = @splat(0x33),
        .roles = .{ @splat(1), @splat(2), @splat(3) },
        .limits = .{ .max_bytes = 16384, .max_frames = 100, .max_records = 80, .max_frame_bytes = 512 },
    };
}
fn testBegin(role: order.Role, sequence: u64, operation: u64) order.Record {
    return .{ .role = role, .sequence = sequence, .operation = operation, .point_ordinal = 1, .kind = .begin, .edge = .before };
}
fn testEnd(role: order.Role, sequence: u64, operation: u64, ordinal: u64) order.Record {
    return .{ .role = role, .sequence = sequence, .operation = operation, .point_ordinal = ordinal, .kind = .end, .edge = .after, .point_count = ordinal, .result_code = 71 };
}
fn testReceipt(record: order.Record) order.EndpointReceipt {
    return .{ .role = record.role, .kind = record.kind, .sequence = record.sequence, .operation = record.operation, .point_ordinal = record.point_ordinal, .result_code = record.result_code };
}
fn testReadToTerminal(decoder: *Decoder) !Terminal {
    while (try decoder.next()) |event| switch (event) {
        .terminal => |terminal| return terminal,
        else => {},
    };
    return error.TestMissingTerminal;
}
/// Test-only raw rewriter: recompute every hash after a deliberately malformed
/// field. These cases test structure rather than relying on corruption hashes.
fn testRehash(bytes: []u8) void {
    var previous = hash(bytes[0..header_size]);
    var pos: usize = header_size;
    while (pos < bytes.len) {
        const body_len = std.mem.readInt(u32, bytes[pos..][0..4], .little);
        const size: usize = frame_overhead + body_len;
        @memcpy(bytes[pos + 16 ..][0..32], &previous);
        previous = hash(bytes[pos..][0 .. size - 32]);
        @memcpy(bytes[pos + size - 32 ..][0..32], &previous);
        pos += size;
    }
}
fn testWritePair(buffer: *TestBuffer, scratch: []u8) !void {
    var encoder = try Encoder.init(testHeader(), buffer.sink(), scratch);
    try encoder.writeRecord(testBegin(.control, 1, 1));
    try encoder.writeRecord(testEnd(.control, 2, 1, 2));
    _ = try encoder.finish(.complete);
}

test "semantic tape fixed LE header and empty structural terminal" {
    var bytes: [1024]u8 = undefined;
    var scratch: [512]u8 = undefined;
    var buffer: TestBuffer = .{ .bytes = &bytes, .chunk = 1 };
    const header = testHeader();
    var encoder = try Encoder.init(header, buffer.sink(), &scratch);
    const terminal = try encoder.finish(.complete);
    try std.testing.expect(!publication_enabled);
    try std.testing.expectEqualSlices(u8, magic, bytes[0..8]);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 192, 0, 1, 2, 3, 4 }, bytes[8..16]);
    try std.testing.expectEqual(@as(u64, header_size + frame_overhead + terminal_size), terminal.bytes);
    try std.testing.expectEqual(@as(u64, 1), terminal.frames);
    try std.testing.expectEqual(@as(u64, 0), terminal.records);
    try std.testing.expectEqual(@as(u64, 0), terminal.payloads);
    const write_calls = buffer.calls;
    try std.testing.expectError(error.AlreadyFinished, encoder.finish(.incomplete));
    try std.testing.expectEqual(write_calls, buffer.calls);
    var decoder = try Decoder.init(buffer.source(), &scratch, header.limits);
    try std.testing.expectEqualDeep(header, decoder.header);
    const event = (try decoder.next()).?;
    try std.testing.expectEqualDeep(terminal, event.terminal);
    const read_calls = buffer.calls;
    try std.testing.expect((try decoder.next()) == null);
    try std.testing.expect((try decoder.next()) == null);
    try std.testing.expectEqual(read_calls, buffer.calls);
    try std.testing.expectEqual(buffer.used, buffer.pos);
}

test "semantic tape actual records repeated all-role operations and late opaque payload" {
    if (!order.supported_target) return error.SkipZigTest;
    var bytes: [16384]u8 = undefined;
    var scratch: [512]u8 = undefined;
    var buffer: TestBuffer = .{ .bytes = &bytes, .chunk = 7 };
    var encoder = try Encoder.init(testHeader(), buffer.sink(), &scratch);
    var expected: [48]order.Record = undefined;
    var count: usize = 0;
    var late: order.EndpointReceipt = undefined;
    for ([_]order.Role{ .control, .render, .worker }) |role| {
        var storage: order.Storage(4) = .{};
        try storage.initInPlace(role);
        for (1..5) |operation| {
            const begin = storage.collector.beginReceipt(operation).?;
            storage.collector.point(.ring_consumed, .before, 0x1122334455667788, 91, null);
            storage.collector.point(.ring_consumed, .after, 0x1122334455667788, 91, 0);
            const end = storage.collector.endReceipt(71).?;
            if (role == .render and operation == 1) late = end;
            // Real receipt, serialized before its matching queued order record.
            try encoder.writePayload(.operation, begin, "op");
            while (storage.collector.pop()) |record| {
                expected[count] = record;
                count += 1;
                try encoder.writeRecord(record);
            }
        }
    }
    // Its lane has advanced three operations, but the owned endpoint remains
    // transportable. No latest-operation history guess may reject this binding.
    try encoder.writePayload(.pcm, late, &.{ 0, 255, 128, 17 });
    const written = try encoder.finish(.complete);
    try std.testing.expectEqual(@as(usize, 48), count);
    try std.testing.expectEqual(@as(u64, 48), written.records);
    try std.testing.expectEqual(@as(u64, 13), written.payloads);
    try std.testing.expectEqual(@as(u64, 62), written.frames);
    var decoder = try Decoder.init(buffer.source(), &scratch, testHeader().limits);
    var record_index: usize = 0;
    var payload_index: usize = 0;
    var saw_terminal = false;
    while (try decoder.next()) |event| switch (event) {
        .record => |record| {
            try std.testing.expectEqualDeep(expected[record_index], record);
            record_index += 1;
        },
        .payload => |payload| {
            if (payload_index == 12) {
                try std.testing.expectEqual(PayloadTag.pcm, payload.tag);
                try std.testing.expectEqualDeep(late, payload.endpoint);
                try std.testing.expectEqualSlices(u8, &.{ 0, 255, 128, 17 }, payload.bytes);
            } else {
                try std.testing.expectEqual(PayloadTag.operation, payload.tag);
                try std.testing.expectEqual(order.Kind.begin, payload.endpoint.kind);
                try std.testing.expectEqualSlices(u8, "op", payload.bytes);
            }
            try std.testing.expectEqualDeep(testHeader().roles[roleIndex(payload.endpoint.role)], payload.role_identity);
            payload_index += 1;
        },
        .terminal => |terminal| {
            try std.testing.expectEqualDeep(written, terminal);
            saw_terminal = true;
        },
    };
    try std.testing.expect(saw_terminal);
    try std.testing.expectEqual(count, record_index);
    try std.testing.expectEqual(@as(usize, 13), payload_index);
}

test "semantic tape incomplete terminal closes a valid prefix with open operations" {
    var bytes: [2048]u8 = undefined;
    var scratch: [512]u8 = undefined;
    var buffer: TestBuffer = .{ .bytes = &bytes };
    var encoder = try Encoder.init(testHeader(), buffer.sink(), &scratch);
    for ([_]order.Role{ .control, .render, .worker }) |role| try encoder.writeRecord(testBegin(role, 1, 1));
    const terminal = try encoder.finish(.incomplete);
    try std.testing.expectEqualDeep([3]u64{ 1, 1, 1 }, terminal.role_sequences);
    try std.testing.expectEqualDeep([3]u64{ 1, 1, 1 }, terminal.role_operations);
    var decoder = try Decoder.init(buffer.source(), &scratch, testHeader().limits);
    try std.testing.expectEqualDeep(terminal, try testReadToTerminal(&decoder));
    // Rehashed .complete is still rejected: integrity cannot replace end seals.
    bytes[buffer.used - frame_overhead - terminal_size + 48] = @intFromEnum(Status.complete);
    testRehash(bytes[0..buffer.used]);
    buffer.pos = 0;
    decoder = try Decoder.init(buffer.source(), &scratch, testHeader().limits);
    try std.testing.expectError(error.UnsealedOperation, testReadToTerminal(&decoder));
}

test "semantic tape encoder rejects invalid grammar and remains poisoned" {
    var bytes: [2048]u8 = undefined;
    var scratch: [512]u8 = undefined;
    for (0..8) |scenario| {
        var buffer: TestBuffer = .{ .bytes = &bytes };
        var encoder = try Encoder.init(testHeader(), buffer.sink(), &scratch);
        var bad = testBegin(.control, 1, 1);
        const expected_error: anyerror = switch (scenario) {
            0 => blk: { bad.sequence = 2; break :blk error.OrderSequence; },
            1 => blk: { bad.operation = 2; break :blk error.OrderOperation; },
            2 => blk: { bad.point_ordinal = 2; break :blk error.OrderOperation; },
            3 => blk: { bad.value = 0; break :blk error.RecordShape; },
            4 => blk: { bad = testEnd(.control, 1, 1, 2); break :blk error.OrderOperation; },
            5 => blk: {
                try encoder.writeRecord(bad);
                bad = testBegin(.control, 2, 2);
                break :blk error.OrderOperation;
            },
            6 => blk: {
                try encoder.writeRecord(bad);
                bad = testEnd(.control, 2, 1, 2);
                bad.point_count = 3;
                break :blk error.EndSeal;
            },
            7 => blk: {
                try encoder.writeRecord(bad);
                bad = .{ .role = .control, .sequence = 2, .operation = 1, .point_ordinal = 2, .kind = .point, .edge = .before };
                break :blk error.RecordShape;
            },
            else => unreachable,
        };
        const calls = buffer.calls;
        try std.testing.expectError(expected_error, encoder.writeRecord(bad));
        try std.testing.expectError(expected_error, encoder.finish(.incomplete));
        try std.testing.expectEqual(calls, buffer.calls);
    }
    var buffer: TestBuffer = .{ .bytes = &bytes };
    var encoder = try Encoder.init(testHeader(), buffer.sink(), &scratch);
    try encoder.writeRecord(testBegin(.render, 1, 1));
    try std.testing.expectError(error.UnsealedOperation, encoder.finish(.complete));
    try std.testing.expectError(error.UnsealedOperation, encoder.finish(.incomplete));
}

test "semantic tape decoder verifies corruption sequence chain and canonical record fields" {
    var original: [2048]u8 = undefined;
    var scratch: [512]u8 = undefined;
    var original_buffer: TestBuffer = .{ .bytes = &original };
    try testWritePair(&original_buffer, &scratch);
    var bytes: [2048]u8 = undefined;
    for (0..10) |scenario| {
        @memcpy(bytes[0..original_buffer.used], original[0..original_buffer.used]);
        const body = header_size + 48;
        const expected_error: anyerror = switch (scenario) {
            0 => blk: { bytes[body + 8] ^= 1; break :blk error.HashMismatch; },
            1 => blk: { bytes[header_size + 8] = 2; break :blk error.FrameSequence; },
            2 => blk: { bytes[header_size + 16] ^= 1; break :blk error.ChainMismatch; },
            3 => blk: { bytes[header_size + 5] = 1; break :blk error.ReservedBits; },
            4 => blk: { bytes[body] = 3; break :blk error.InvalidRole; },
            5 => blk: { bytes[body + 1] = 3; break :blk error.InvalidKind; },
            6 => blk: { bytes[body + 2] = 2; break :blk error.InvalidEdge; },
            7 => blk: { bytes[body + 3] = 2; break :blk error.RecordShape; },
            8 => blk: { bytes[body + 8] = 2; break :blk error.OrderSequence; },
            9 => blk: { bytes[body + 48] = 1; break :blk error.RecordShape; },
            else => unreachable,
        };
        if (scenario >= 4) testRehash(bytes[0..original_buffer.used]);
        var buffer: TestBuffer = .{ .bytes = &bytes, .used = original_buffer.used };
        var decoder = try Decoder.init(buffer.source(), &scratch, testHeader().limits);
        try std.testing.expectError(expected_error, decoder.next());
        const calls = buffer.calls;
        try std.testing.expectError(expected_error, decoder.next());
        try std.testing.expectEqual(calls, buffer.calls);
    }
}

test "semantic tape rehashed terminal count mismatches and trailing bytes are rejected" {
    var original: [2048]u8 = undefined;
    var scratch: [512]u8 = undefined;
    var original_buffer: TestBuffer = .{ .bytes = &original };
    try testWritePair(&original_buffer, &scratch);
    var bytes: [2048]u8 = undefined;
    // Every independent total and every role sequence/operation is enforced.
    for (0..10) |field| {
        @memcpy(bytes[0..original_buffer.used], original[0..original_buffer.used]);
        const terminal_body = original_buffer.used - frame_overhead - terminal_size + 48;
        bytes[terminal_body + 8 + field * 8] ^= 1;
        testRehash(bytes[0..original_buffer.used]);
        var buffer: TestBuffer = .{ .bytes = &bytes, .used = original_buffer.used };
        var decoder = try Decoder.init(buffer.source(), &scratch, testHeader().limits);
        try std.testing.expectError(error.TerminalCounts, testReadToTerminal(&decoder));
    }
    @memcpy(bytes[0..original_buffer.used], original[0..original_buffer.used]);
    bytes[original_buffer.used] = 0;
    var buffer: TestBuffer = .{ .bytes = &bytes, .used = original_buffer.used + 1 };
    var decoder = try Decoder.init(buffer.source(), &scratch, testHeader().limits);
    try std.testing.expectError(error.TrailingBytes, testReadToTerminal(&decoder));
    try std.testing.expectEqual(original_buffer.used + 1, buffer.pos);
    const calls = buffer.calls;
    try std.testing.expectError(error.TrailingBytes, decoder.next());
    try std.testing.expectEqual(calls, buffer.calls);
}

test "semantic tape every truncated prefix is rejected including missing terminal" {
    var bytes: [2048]u8 = undefined;
    var scratch: [512]u8 = undefined;
    var writer: TestBuffer = .{ .bytes = &bytes };
    try testWritePair(&writer, &scratch);
    for (0..writer.used) |length| {
        var buffer: TestBuffer = .{ .bytes = &bytes, .used = length, .chunk = 31 };
        if (length < header_size) {
            try std.testing.expectError(error.Truncated, Decoder.init(buffer.source(), &scratch, testHeader().limits));
        } else {
            var decoder = try Decoder.init(buffer.source(), &scratch, testHeader().limits);
            try std.testing.expectError(error.Truncated, testReadToTerminal(&decoder));
            const calls = buffer.calls;
            try std.testing.expectError(error.Truncated, decoder.next());
            try std.testing.expectEqual(calls, buffer.calls);
        }
        try std.testing.expectEqual(length, buffer.pos);
    }
}

test "semantic tape limits reject unbounded frames before reading their bodies" {
    var bytes: [2048]u8 = undefined;
    var scratch: [512]u8 = undefined;
    var writer: TestBuffer = .{ .bytes = &bytes };
    try testWritePair(&writer, &scratch);
    std.mem.writeInt(u32, bytes[header_size..][0..4], std.math.maxInt(u32), .little);
    var buffer: TestBuffer = .{ .bytes = &bytes, .used = writer.used, .chunk = 1 };
    var decoder = try Decoder.init(buffer.source(), &scratch, testHeader().limits);
    try std.testing.expectError(error.FrameLimit, decoder.next());
    try std.testing.expectEqual(@as(usize, header_size + 48), buffer.pos);
    // The header's limits are admission requests, never authority to exceed a
    // caller cap. Rejection occurs before any frame bytes are consumed.
    buffer.pos = 0;
    var cap = testHeader().limits;
    cap.max_bytes -= 1;
    try std.testing.expectError(error.LimitsExceeded, Decoder.init(buffer.source(), &scratch, cap));
    try std.testing.expectEqual(@as(usize, header_size), buffer.pos);
    buffer.pos = 0;
    try std.testing.expectError(error.ScratchTooSmall, Decoder.init(buffer.source(), scratch[0..header_size], testHeader().limits));
    try std.testing.expectEqual(@as(usize, header_size), buffer.pos);
}

test "semantic tape bounded total bytes frame work and records include terminal" {
    var bytes: [2048]u8 = undefined;
    var scratch: [512]u8 = undefined;
    for (0..3) |scenario| {
        var buffer: TestBuffer = .{ .bytes = &bytes };
        var header = testHeader();
        const expected_error: anyerror = switch (scenario) {
            0 => blk: { header.limits.max_bytes = header_size + frame_overhead + terminal_size; break :blk error.ByteLimit; },
            1 => blk: { header.limits.max_frames = 1; header.limits.max_records = 1; break :blk error.FrameCountLimit; },
            2 => blk: { header.limits.max_records = 0; break :blk error.RecordLimit; },
            else => unreachable,
        };
        var encoder = try Encoder.init(header, buffer.sink(), &scratch);
        if (scenario < 2) {
            try encoder.writeRecord(testBegin(.control, 1, 1));
            try std.testing.expectError(expected_error, encoder.finish(.incomplete));
        } else {
            try std.testing.expectError(expected_error, encoder.writeRecord(testBegin(.control, 1, 1)));
        }
        const calls = buffer.calls;
        try std.testing.expectError(expected_error, encoder.finish(.incomplete));
        try std.testing.expectEqual(calls, buffer.calls);
        try std.testing.expect(buffer.used <= header.limits.max_bytes);
    }
    // Exact-fit empty terminal succeeds, including the bounded EOF probe.
    var header = testHeader();
    header.limits = .{ .max_bytes = header_size + frame_overhead + terminal_size, .max_frames = 1, .max_records = 0, .max_frame_bytes = frame_overhead + terminal_size };
    var buffer: TestBuffer = .{ .bytes = &bytes, .chunk = 1 };
    var encoder = try Encoder.init(header, buffer.sink(), &scratch);
    _ = try encoder.finish(.complete);
    try std.testing.expectEqual(header.limits.max_bytes, buffer.used);
    buffer.calls = 0;
    var decoder = try Decoder.init(buffer.source(), &scratch, header.limits);
    _ = try testReadToTerminal(&decoder);
    try std.testing.expectEqual(header.limits.max_bytes + 1, buffer.calls);
}

test "semantic tape payload bound shape role identity and explicit opaque acceptance" {
    var bytes: [4096]u8 = undefined;
    var scratch: [512]u8 = undefined;
    const endpoint = testReceipt(testBegin(.worker, 91, 80));
    var buffer: TestBuffer = .{ .bytes = &bytes };
    var encoder = try Encoder.init(testHeader(), buffer.sink(), &scratch);
    const body: [512 - frame_overhead - binding_size]u8 = @splat(42);
    // Deliberately unobserved and duplicated bindings are transport-valid.
    // This test prevents structural completion from implying semantic coverage.
    try encoder.writePayload(.raw_worker_fact, endpoint, &body);
    try encoder.writePayload(.raw_worker_fact, endpoint, "");
    _ = try encoder.finish(.complete);
    var decoder = try Decoder.init(buffer.source(), &scratch, testHeader().limits);
    try std.testing.expectEqualSlices(u8, &body, (try decoder.next()).?.payload.bytes);
    try std.testing.expectEqual(@as(usize, 0), (try decoder.next()).?.payload.bytes.len);
    try std.testing.expectEqual(Status.complete, (try decoder.next()).?.terminal.status);
    bytes[header_size + 48 + 4] ^= 1;
    testRehash(bytes[0..buffer.used]);
    buffer.pos = 0;
    decoder = try Decoder.init(buffer.source(), &scratch, testHeader().limits);
    try std.testing.expectError(error.RoleIdentityMismatch, decoder.next());
    buffer = .{ .bytes = &bytes };
    encoder = try Encoder.init(testHeader(), buffer.sink(), &scratch);
    const too_large: [body.len + 1]u8 = @splat(0);
    try std.testing.expectError(error.FrameLimit, encoder.writePayload(.pcm, endpoint, &too_large));
    try std.testing.expectEqual(@as(usize, header_size), buffer.used);
    for (0..5) |scenario| {
        buffer = .{ .bytes = &bytes };
        encoder = try Encoder.init(testHeader(), buffer.sink(), &scratch);
        var bad = endpoint;
        switch (scenario) {
            0 => bad.sequence = 0,
            1 => bad.operation = 0,
            2 => bad.point_ordinal = 2,
            3 => bad.result_code = 1,
            4 => bad.kind = .point,
            else => unreachable,
        }
        try std.testing.expectError(error.EndpointShape, encoder.writePayload(.operation, bad, ""));
        try std.testing.expectEqual(@as(usize, header_size), buffer.used);
    }
}

test "semantic tape sink failures remain sticky even after writing the whole frame" {
    var bytes: [2048]u8 = undefined;
    var scratch: [512]u8 = undefined;
    for (0..5) |scenario| {
        var buffer: TestBuffer = .{ .bytes = &bytes };
        var encoder = try Encoder.init(testHeader(), buffer.sink(), &scratch);
        buffer.write_fault = switch (scenario) { 0 => .zero, 1 => .overreport, 2 => .before, 3 => .halfway, 4 => .after_all, else => unreachable };
        const expected_error: anyerror = if (scenario < 2) error.InvalidWrite else error.TestWriteFailure;
        try std.testing.expectError(expected_error, encoder.writeRecord(testBegin(.control, 1, 1)));
        const calls = buffer.calls;
        const size = buffer.used;
        buffer.write_fault = .none;
        try std.testing.expectError(expected_error, encoder.writeRecord(testBegin(.control, 1, 1)));
        try std.testing.expectError(expected_error, encoder.finish(.incomplete));
        try std.testing.expectEqual(calls, buffer.calls);
        try std.testing.expectEqual(size, buffer.used);
        try std.testing.expectEqual(@as(u64, 0), encoder.state.frames);
        try std.testing.expectEqual(@as(u64, header_size), encoder.state.bytes);
        try std.testing.expect(!encoder.finished);
        var decoder = try Decoder.init(buffer.source(), &scratch, testHeader().limits);
        try std.testing.expectError(error.Truncated, testReadToTerminal(&decoder));
    }
    // All terminal bytes can land while the sink still reports failure. The
    // decoder sees only bytes and cannot recover the writer's missing success.
    // Therefore even a structurally complete decoder result is not export_ack.
    var buffer: TestBuffer = .{ .bytes = &bytes };
    var encoder = try Encoder.init(testHeader(), buffer.sink(), &scratch);
    buffer.write_fault = .after_all;
    try std.testing.expectError(error.TestWriteFailure, encoder.finish(.complete));
    const calls = buffer.calls;
    buffer.write_fault = .none;
    try std.testing.expectError(error.TestWriteFailure, encoder.finish(.complete));
    try std.testing.expectEqual(calls, buffer.calls);
    try std.testing.expect(!encoder.finished);
    var decoder = try Decoder.init(buffer.source(), &scratch, testHeader().limits);
    try std.testing.expectEqual(Status.complete, (try testReadToTerminal(&decoder)).status);
    try std.testing.expect(!publication_enabled);
}

test "semantic tape source failures and invalid callback counts are sticky" {
    var bytes: [2048]u8 = undefined;
    var scratch: [512]u8 = undefined;
    var writer: TestBuffer = .{ .bytes = &bytes };
    try testWritePair(&writer, &scratch);
    for (0..2) |scenario| {
        var buffer: TestBuffer = .{ .bytes = &bytes, .used = writer.used };
        var decoder = try Decoder.init(buffer.source(), &scratch, testHeader().limits);
        buffer.read_fault = if (scenario == 0) .overreport else .before;
        const expected_error: anyerror = if (scenario == 0) error.InvalidRead else error.TestReadFailure;
        try std.testing.expectError(expected_error, decoder.next());
        const calls = buffer.calls;
        buffer.read_fault = .none;
        try std.testing.expectError(expected_error, decoder.next());
        try std.testing.expectEqual(calls, buffer.calls);
    }
}

test "semantic tape checked arithmetic and header preconditions fail before IO" {
    try std.testing.expectError(error.CounterOverflow, increment(std.math.maxInt(u64)));
    try std.testing.expectError(error.CounterOverflow, add(std.math.maxInt(u64) - 3, 4));
    var lane: Lane = .{ .sequence = std.math.maxInt(u64) };
    try std.testing.expectError(error.CounterOverflow, lane.accept(testBegin(.control, 1, 1)));
    lane = .{ .operation = std.math.maxInt(u64) };
    try std.testing.expectError(error.CounterOverflow, lane.accept(testBegin(.control, 1, 1)));
    lane = .{ .active = true, .operation = 1, .ordinal = std.math.maxInt(u64) };
    try std.testing.expectError(error.CounterOverflow, lane.accept(testEnd(.control, 1, 1, 2)));
    var bytes: [2048]u8 = undefined;
    var scratch: [512]u8 = undefined;
    for (0..6) |scenario| {
        var buffer: TestBuffer = .{ .bytes = &bytes };
        var header = testHeader();
        switch (scenario) {
            0 => header.roles[0] = @splat(0),
            1 => header.roles[2] = header.roles[1],
            2 => header.limits.max_frame_bytes = hard_max_frame + 1,
            3 => header.limits.max_bytes = std.math.maxInt(u64),
            4 => header.limits.max_frames = 0,
            5 => header.limits.max_records = header.limits.max_frames + 1,
            else => unreachable,
        }
        try std.testing.expectError(error.InvalidHeader, Encoder.init(header, buffer.sink(), &scratch));
        try std.testing.expectEqual(@as(usize, 0), buffer.calls);
    }
    var buffer: TestBuffer = .{ .bytes = &bytes };
    try std.testing.expectError(error.ScratchTooSmall, Encoder.init(testHeader(), buffer.sink(), scratch[0..191]));
    try std.testing.expectEqual(@as(usize, 0), buffer.calls);
}

test "semantic tape decoder independently enforces declared byte frame and record budgets" {
    var original: [2048]u8 = undefined;
    var scratch: [512]u8 = undefined;
    var writer: TestBuffer = .{ .bytes = &original };
    try testWritePair(&writer, &scratch);
    var bytes: [2048]u8 = undefined;
    for (0..3) |scenario| {
        @memcpy(bytes[0..writer.used], original[0..writer.used]);
        var header = testHeader();
        const expected_error: anyerror = switch (scenario) {
            0 => blk: { header.limits.max_bytes = header_size + frame_overhead + terminal_size; break :blk error.ByteLimit; },
            1 => blk: { header.limits.max_frames = 1; header.limits.max_records = 1; break :blk error.FrameCountLimit; },
            2 => blk: { header.limits.max_records = 0; break :blk error.RecordLimit; },
            else => unreachable,
        };
        encodeHeader(header, bytes[0..header_size]);
        testRehash(bytes[0..writer.used]);
        var buffer: TestBuffer = .{ .bytes = &bytes, .used = writer.used, .chunk = 1 };
        var decoder = try Decoder.init(buffer.source(), &scratch, testHeader().limits);
        if (scenario < 2) _ = try decoder.next();
        try std.testing.expectError(expected_error, decoder.next());
        try std.testing.expectEqual(@as(usize, header_size + frame_overhead + record_size), buffer.pos);
        const calls = buffer.calls;
        try std.testing.expectError(expected_error, decoder.next());
        try std.testing.expectEqual(calls, buffer.calls);
    }
}

test "semantic tape hard 64 KiB frame boundary round trips with fixed buffers" {
    var bytes: [header_size + hard_max_frame + frame_overhead + terminal_size]u8 = undefined;
    var scratch: [hard_max_frame]u8 = undefined;
    const body: [hard_max_frame - frame_overhead - binding_size]u8 = @splat(0xA7);
    var header = testHeader();
    header.limits = .{ .max_bytes = bytes.len, .max_frames = 2, .max_records = 0, .max_frame_bytes = hard_max_frame };
    var buffer: TestBuffer = .{ .bytes = &bytes, .chunk = 101 };
    var encoder = try Encoder.init(header, buffer.sink(), &scratch);
    try encoder.writePayload(.pcm, testReceipt(testBegin(.render, 1, 1)), &body);
    try std.testing.expectEqual(@as(usize, header_size + hard_max_frame), buffer.used);
    const written = try encoder.finish(.complete);
    try std.testing.expectEqual(@as(u64, bytes.len), written.bytes);
    var decoder = try Decoder.init(buffer.source(), &scratch, header.limits);
    const payload = (try decoder.next()).?.payload;
    try std.testing.expectEqualSlices(u8, &body, payload.bytes);
    try std.testing.expectEqualDeep(written, (try decoder.next()).?.terminal);
    try std.testing.expect((try decoder.next()) == null);
}


test "V1 transport does not acquire Live guard or readiness envelope semantics" {
    for ([_]order.Site{ .service_slot_guard_open, .service_slot_guard_close, .service_slot_guard_render_claim, .service_slot_guard_render_release, .runtime_readiness_outer_before, .runtime_readiness_outer_after, .runtime_load_state_read, .runtime_load_state_publish, .runtime_load_state_claim, .runtime_worker_service_read, .runtime_worker_service_publish }) |site| {
        var lane: Lane = .{};
        try lane.accept(testBegin(.render, 1, 1));
        try std.testing.expectError(error.InvalidSite, lane.accept(.{
            .role = .render, .sequence = 2, .operation = 1, .point_ordinal = 2,
            .kind = .point, .site = site, .edge = .before,
        }));
    }
}

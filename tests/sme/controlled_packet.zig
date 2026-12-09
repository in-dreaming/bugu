//! Private same-build controlled-overlap packets. Publication stays disabled.
//! Wire frames, public host calls and expanded checkpoint coordinates are
//! independent sequences. Neither hashes nor decoded observations grant replay
//! admission. All memory is caller-owned and every bound fails closed.
const std = @import("std");
const f = @import("sme-stream-reload-fixture");
pub const values = @import("controlled_wire_values.zig");
pub const codec = values.codec;
pub const grammar = f.music.live_tick_capture.grammar;
const Sha = std.crypto.hash.sha2.Sha256;
pub const publication_enabled = false;
pub const Scope = enum { post_load, lifecycle };
const Shared = @This();
pub const Lifecycle = @import("controlled_lifecycle_packet.zig");
pub fn Namespace(comptime scope: Scope) type {
    return if (scope == .post_load) Shared else Lifecycle;
}
pub const block_capacity = 1024 * 1024;
pub const max_frame = 512;
pub const frame_prefix = 20;
pub const frame_overhead = frame_prefix + 32;
pub const block_prefix = 16;
pub const max_block_calls = 128;
pub const max_points_per_operation = 16_384;
pub const max_calls = 32_768;
pub const max_wire_frames = 1_000_000;
pub const max_expanded_points = 16_000_000;
pub const service_job_slots = f.rt.streaming.release_profile.job_capacity;
pub const service_stream_slots = f.rt.streaming.release_profile.max_streams;
pub const file_limit = 512 * 1024 * 1024;
pub const Role = enum(u8) { control = 0, worker = 1, render = 2 };
pub const Kind = enum(u8) { start = 1, worker = 2, tick = 3, render = 4, stop = 5, trace_drain = 6, receipt_poll = 7, snapshot = 8 };
pub const Tag = enum(u8) { call = 1, result = 2, raw_clock = 3, scan = 4, point = 5, control_binding = 6, completed_identity = 7, terminal = 255 };
pub const Bootstrap = struct {
    owner_tick: u64,
    control_frame: u64,
    stream_control_tick: u64,
    scheduled_frame: u64,
    renderer_frame: u64,
    observation_sequence: u64,
    observation_frame: u64,
    next_job: u64,
    next_snapshot: u64,
    throughput_available: bool,
    throughput_value: u64,
    throughput_version: u32,
};
pub const Header = struct {
    magic: [8]u8 = "SMECCP01".*,
    wire_version: u16 = 1,
    profile: u16 = grammar.profile_id,
    rules: u16 = grammar.semantic_rules_version,
    scope: u8 = 1, // controlled after_scan, actual post-load through Stop
    max_cuts: u8,
    identity: grammar.Identity,
    compiled_bank_hash: [32]u8,
    source_ids: [4]u64,
    sample_rate: u32,
    quantum: u32,
    channels: u16,
    seed: u64,
    context: u64,
    context_kind: u8,
    control_driver: u8,
    service_profile_hash: [32]u8,
    bank: values.BankRef,
    bootstrap: Bootstrap,
    max_bytes: u64 = file_limit,
    max_host_calls: u64 = max_calls,
    max_records: u64 = max_wire_frames,
    max_frame_bytes: u32 = max_frame,
    max_scan_pairs: u16 = 8,
    max_points: u64 = max_expanded_points,
    max_operation_points: u32 = max_points_per_operation,
};
pub const header_bytes = codec.maxSize(Header) + 32;
comptime {
    @setEvalBranchQuota(50_000);
    if (header_bytes != 531) @compileError("controlled header layout changed");
}
pub fn hash(bytes: []const u8) [32]u8 {
    var out: [32]u8 = undefined;
    Sha.hash(bytes, &out, .{});
    return out;
}
// These entry points deliberately do not auto-detect the private scope. The
// ordinary post-load caller cannot acquire lifecycle admission by relabeling
// bytes, and the lifecycle caller cannot accept a post-load bootstrap header.
pub fn encodeHeader(header: Header, out: *[header_bytes]u8) !void {
    return encodeHeaderFor(.post_load, header, out);
}
pub fn decodeHeader(bytes: *const [header_bytes]u8) !Header {
    return decodeHeaderFor(.post_load, bytes);
}
/// Explicit full-lifecycle envelope. The default v1 decoder still rejects it.
pub fn encodeLifecycleHeader(header: Header, out: *[header_bytes]u8) !void {
    return encodeHeaderFor(.lifecycle, header, out);
}
pub fn decodeLifecycleHeader(bytes: *const [header_bytes]u8) !Header {
    return decodeHeaderFor(.lifecycle, bytes);
}
fn encodeHeaderFor(comptime scope: Scope, header: Header, out: *[header_bytes]u8) !void {
    try validateHeaderFor(scope, header);
    var enc: codec.Encoder = .{ .bytes = out[0 .. header_bytes - 32] };
    try enc.put(header);
    if (enc.offset != header_bytes - 32) return error.CompactNoncanonical;
    @memcpy(out[header_bytes - 32 ..], &hash(out[0 .. header_bytes - 32]));
}
fn decodeHeaderFor(comptime scope: Scope, bytes: *const [header_bytes]u8) !Header {
    if (!std.mem.eql(u8, bytes[header_bytes - 32 ..], &hash(bytes[0 .. header_bytes - 32]))) return error.CompactHash;
    var dec: codec.Decoder = .{ .bytes = bytes[0 .. header_bytes - 32] };
    const header = try dec.get(Header);
    try dec.finish();
    try validateHeaderFor(scope, header);
    return header;
}
fn validateHeaderFor(comptime scope: Scope, h: Header) !void {
    const version: u16 = if (scope == .post_load) 1 else 2;
    const scope_code: u8 = if (scope == .post_load) 1 else 2;
    if (!std.mem.eql(u8, &h.magic, "SMECCP01") or h.wire_version != version or h.profile != grammar.profile_id or
        h.rules != grammar.semantic_rules_version or h.scope != scope_code or (h.max_cuts != 1 and h.max_cuts != 2) or
        h.sample_rate != 48000 or h.quantum != 256 or h.channels != 2 or h.context_kind != 1 or h.control_driver != 1 or
        h.max_bytes != file_limit or h.max_host_calls != max_calls or h.max_records != max_wire_frames or
        h.max_frame_bytes != max_frame or h.max_scan_pairs != 8 or h.max_points != max_expanded_points or
        h.max_operation_points != max_points_per_operation) return error.CompactUnsupported;
    if (h.context == 0 or std.mem.allEqual(u8, &h.identity.session, 0) or std.mem.allEqual(u8, &h.identity.bank, 0) or
        std.mem.allEqual(u8, &h.identity.build, 0)) return error.CompactIdentity;
    if (!std.mem.eql(u8, &h.service_profile_hash, &f.rt.streaming.release_profile.hash())) return error.CompactIdentity;
    if (scope == .post_load) {
        if (h.bank.context != h.context or h.bank.index != 0 or h.bank.incarnation == 0 or h.bank.asset_generation == 0)
            return error.CompactIdentity;
    } else {
        // Every field, including the availability bool, is reserved zero. A
        // fresh owner must supply its own later BankRef/bootstrap milestone.
        if (!std.meta.eql(h.bank, std.mem.zeroes(values.BankRef)) or !std.meta.eql(h.bootstrap, std.mem.zeroes(Bootstrap)))
            return error.CompactReservedBootstrap;
    }
    for (h.identity.sources, h.source_ids, 0..) |source, id, index| {
        if (id == 0 or std.mem.allEqual(u8, &source, 0)) return error.CompactIdentity;
        for (h.source_ids[0..index]) |previous| if (previous == id) return error.CompactIdentity;
    }
}
pub const Call = union(Kind) {
    start: struct { bank: values.BankRef, state: u64 },
    worker: struct { method: u8 = 1 }, // existing workerOne -> actual WorkerV1
    tick: struct { drain: u32, allow_cut: bool, cut_limit: u8 }, // explicit private recipe policy
    render: struct { frames: u32, channels: u16, path: u8, anchor: u8, parent: u64, occurrence: u64 },
    stop: struct { bank: values.BankRef, mode: u8 = 1 },
    trace_drain: struct { inputs: u32, schedule: u32 },
    receipt_poll: void,
    snapshot: void,
};
pub const Called = struct { operation: u64, value: Call };
pub const ReturnValue = union(Kind) {
    start: values.Ticket,
    worker: bool,
    tick: values.TickOutcome,
    render: u32,
    stop: values.Ticket,
    trace_drain: values.TraceDrain,
    receipt_poll: ?values.Receipt,
    snapshot: values.Status,
};
pub const ResultTag = enum(u8) { returned = 1, failed = 2 };
pub const Result = union(ResultTag) {
    returned: ReturnValue,
    failed: struct { kind: Kind, reason: values.Reason },
};
pub const RawClock = struct { stage: enum(u8) { begin = 1, end = 2 }, job: u64, value: u64, available: bool, error_code: u32 };
pub const ControlBinding = struct {
    chunk: u64,
    operation: u64,
    tick: u64,
    first_record: u64,
    records: u64,
    offset: u64,
    bytes: u32,
    digest: [32]u8,
};
pub const CompletedIdentity = struct {
    attempt: u64,
    slot: u16,
    job: u64,
    handle_index: u16,
    handle_generation: u64,
    asset_generation: u64,
    transport_epoch: u64,
};
pub const Terminal = struct {
    wire_frames: [3]u64,
    calls: [3]u64,
    points: [3]u64,
    total_bytes: u64,
    body_hash: [32]u8,
    control_bytes: u64,
    control_chunks: u64,
    control_hash: [32]u8,
    scope: u8 = 1,
    lifecycle: u8 = 0, // no bootstrap or cleanup capture claim
    owner_destroyed: bool,
    worker_joined: bool,
    provider_closed: bool,
};
pub const Domain = enum(u8) { service = 1, runtime = 2 };
pub const Edge = enum(u8) { before = 1, after = 2 };
pub const Point = struct {
    sequence: u64,
    operation: u64,
    ordinal: u64,
    domain: Domain,
    site: u8,
    edge: Edge,
    index: u64,
    generation: u64,
    value: u64,
};
pub const Scan = struct {
    sequence: u64,
    operation: u64,
    ordinal: u64,
    first_slot: u16,
    pairs: u8,
    site: u8,
    identity_mask: u8 = 0,
    states: u16,
};
// Explicit private codes. Native enum ordinals are never wire codes.
pub const ServiceSite = enum(u8) {
    availability_readiness_sequence_before = 1,
    availability_readiness_frame = 2,
    availability_readiness_control_consumed = 3,
    availability_readiness_produced = 4,
    availability_readiness_sequence_after = 5,
    availability_acceptance_sequence_before = 6,
    availability_acceptance_frame = 7,
    availability_acceptance_control_consumed = 8,
    availability_acceptance_produced = 9,
    availability_acceptance_sequence_after = 10,
    stream_ring_consumed = 11,
    stream_ring_produced = 12,
    stream_produced = 13,
    stream_observation_frame = 14,
    worker_claim = 15,
    worker_scan = 16,
    worker_running = 17,
    worker_completed = 18,
    worker_idle = 19,
    job_queued = 20,
    job_free = 21,
    worker_cancel = 22,
    worker_stopped = 23,
    acceptance_scan = 24,
    publication_release = 25,
    publication_frontier = 26,
    visibility_head = 27,
    visibility_produced = 28,
    visibility_stopped = 29,
    visibility_release = 30,
    visibility_poll = 31,
    visibility_ack = 32,
    readiness_stopped_first = 33,
    readiness_stopped_second = 34,
    readiness_sequence = 35,
    readiness_frame = 36,
    readiness_consumed = 37,
    readiness_produced = 38,
    readiness_job = 39,
    readiness_final_sequence = 40,
    render_sequence_odd = 41,
    render_consumed = 42,
    render_frame = 43,
    render_sequence_even = 44,
    stream_close_claim = 45,
    stream_close_pending = 46,
    stream_close_idle = 47,
    service_prepare_claim = 48,
    service_prepare_idle = 49,
    stream_consumed_release = 50,
    stream_close_visibility = 51,
    stream_close_stopped = 52,
    worker_release_progress = 53,
    control_release_progress = 54,
    slot_guard_open = 55,
    slot_guard_close = 56,
    slot_guard_render_claim = 57,
    slot_guard_render_release = 58,
    // Append production observer sites without renumbering existing packet tags.
    initial_entry_consumed = 59,
    initial_entry_cancel = 60,
};
pub fn serviceSite(value: f.rt.streaming.stream.OfflineSite) u8 {
    return @intFromEnum(switch (value) {
        inline else => |v| @field(ServiceSite, @tagName(v)),
    });
}
pub fn runtimeSite(value: f.rt.CausalReplaySite) !u8 {
    return switch (value) {
        .readiness_outer_before => 0x3a,
        .readiness_outer_after => 0x3b,
        else => error.CompactUnsupported,
    };
}
fn isScan(site: u8) bool {
    return site == @intFromEnum(ServiceSite.worker_scan) or site == @intFromEnum(ServiceSite.acceptance_scan);
}
fn validPoint(point: Point) !void {
    if (point.operation == 0 or point.ordinal == 0 or point.ordinal > max_points_per_operation) return error.CompactPoint;
    switch (point.domain) {
        .service => if (point.site == 0 or point.site > @typeInfo(ServiceSite).@"enum".fields.len) return error.CompactPoint,
        .runtime => if (point.site != 0x3a and point.site != 0x3b) return error.CompactPoint,
    }
}
pub fn roleFor(call: Call) Role {
    return switch (call) {
        .worker => .worker,
        .render => .render,
        else => .control,
    };
}
pub fn validateCall(call: Call, header: Header) !void {
    switch (call) {
        .start => |v| if (!std.meta.eql(v.bank, header.bank) or v.state != f.state.value()) return error.CompactCall,
        .stop => |v| if (!std.meta.eql(v.bank, header.bank) or v.mode != 1) return error.CompactCall,
        .worker => |v| if (v.method != 1) return error.CompactCall,
        .tick => |v| if (v.drain != f.rt.max_control_drain or v.cut_limit > header.max_cuts or v.allow_cut != (v.cut_limit != 0)) return error.CompactCall,
        .render => |v| if (v.frames != 256 or v.channels != 2 or (v.path != 1 and v.path != 2) or
            (v.anchor == 0 and (v.path != 1 or v.parent != 0 or v.occurrence != 0)) or
            (v.anchor == 1 and (v.path != 2 or v.parent == 0 or v.occurrence == 0)) or v.anchor > 1) return error.CompactCall,
        .trace_drain => |v| if (v.inputs != 4096 or v.schedule != 4096) return error.CompactCall,
        .receipt_poll, .snapshot => {},
    }
}
pub const State = StateFor(.post_load);
pub fn StateFor(comptime scope: Scope) type {
    const K = Namespace(scope).Kind;
    return struct {
        wire_sequence: u64 = 0,
        host_serial: u64 = 0,
        block: u64 = 0,
        wire_frames: [3]u64 = @splat(0),
        calls: [3]u64 = @splat(0),
        points: [3]u64 = @splat(0),
        local_points: [3]u64 = @splat(0),
        active: [3]u64 = @splat(0),
        active_kind: [3]?K = @splat(null),
        closed: bool = false,
    };
}
pub const Frame = struct { tag: Tag, role: Role, sequence: u64, call: u64, payload: []const u8 };
pub fn decodeFrame(bytes: []const u8) !Frame {
    if (bytes.len < frame_overhead or bytes.len > max_frame) return error.CompactFrameLength;
    if (std.mem.readInt(u16, bytes[0..2], .little) != bytes.len) return error.CompactFrameLength;
    if (!std.mem.eql(u8, bytes[bytes.len - 32 ..], &hash(bytes[0 .. bytes.len - 32]))) return error.CompactHash;
    var dec: codec.Decoder = .{ .bytes = bytes[2 .. bytes.len - 32] };
    const tag = try dec.get(Tag);
    const role = try dec.get(Role);
    const sequence = try dec.get(u64);
    const call = try dec.get(u64);
    return .{ .tag = tag, .role = role, .sequence = sequence, .call = call, .payload = bytes[frame_prefix .. bytes.len - 32] };
}
pub fn decodePayload(comptime T: type, frame: Frame) !T {
    var dec: codec.Decoder = .{ .bytes = frame.payload };
    const value = try dec.get(T);
    try dec.finish();
    return value;
}
pub const Buffer = BufferFor(.post_load);
pub fn BufferFor(comptime scope: Scope) type {
    const P = Namespace(scope);
    return struct {
        const Self = @This();
        bytes: []u8,
        used: usize = block_prefix,
        expected: ?[]const u8 = null,
        state: P.State = .{},
        frames: u32 = 0,
        block_calls: u32 = 0,
        block_points: u32 = 0,
        pending: ?struct { role: Role, call: u64, point: Point } = null,
        scan: ?struct { role: Role, call: u64, value: Scan } = null,
        pub fn begin(self: *Self, expected: ?[]const u8) !void {
            if (self.state.closed or self.pending != null or self.scan != null or !std.mem.allEqual(u64, &self.state.active, 0)) return error.CompactOrder;
            if (self.state.block >= max_calls + 1) return error.CompactBudget;
            self.state.block += 1;
            self.used = block_prefix;
            self.frames = 0;
            self.block_calls = 0;
            self.block_points = 0;
            self.expected = expected;
        }
        fn frame(self: *Self, tag: Tag, role: Role, call: u64, value: anytype) !void {
            if (self.state.wire_sequence == max_wire_frames) return error.CompactBudget;
            var bytes: [max_frame]u8 = undefined;
            var enc: codec.Encoder = .{ .bytes = bytes[frame_prefix .. max_frame - 32] };
            try enc.put(value);
            const length = frame_overhead + enc.offset;
            std.mem.writeInt(u16, bytes[0..2], @intCast(length), .little);
            var prefix: codec.Encoder = .{ .bytes = bytes[2..frame_prefix] };
            try prefix.put(tag);
            try prefix.put(role);
            try prefix.put(self.state.wire_sequence + 1);
            try prefix.put(call);
            @memcpy(bytes[length - 32 .. length], &hash(bytes[0 .. length - 32]));
            if (length + 32 > self.bytes.len - self.used) return error.CompactBlockBudget;
            if (self.expected) |expected| {
                if (self.used > expected.len or length > expected.len - self.used or !std.mem.eql(u8, bytes[0..length], expected[self.used..][0..length])) return error.CompactActualMismatch;
            }
            @memcpy(self.bytes[self.used..][0..length], bytes[0..length]);
            self.used += length;
            self.state.wire_sequence += 1;
            self.state.wire_frames[@intFromEnum(role)] += 1;
            self.frames += 1;
        }
        pub fn flush(self: *Self) !void {
            if (self.scan) |scan| {
                self.scan = null;
                try self.frame(.scan, scan.role, scan.call, scan.value);
            }
            if (self.pending) |pending| {
                self.pending = null;
                try self.frame(.point, pending.role, pending.call, pending.point);
            }
        }
        pub fn emit(self: *Self, tag: Tag, role: Role, value: anytype) !void {
            try self.flush();
            const call = self.state.active[@intFromEnum(role)];
            if (call == 0) return error.CompactOrder;
            try self.frame(tag, role, call, value);
        }
        pub fn beginCall(self: *Self, value: P.Call) !u64 {
            try self.flush();
            const role = P.roleFor(value);
            const lane = @intFromEnum(role);
            if (self.state.active[lane] != 0 or self.state.host_serial == max_calls or self.block_calls == max_block_calls) return error.CompactBudget;
            self.state.host_serial += 1;
            self.state.calls[lane] += 1;
            self.state.local_points[lane] = 0;
            self.state.active[lane] = self.state.host_serial;
            self.state.active_kind[lane] = std.meta.activeTag(value);
            try self.frame(.call, role, self.state.host_serial, P.Called{ .operation = self.state.calls[lane], .value = value });
            self.block_calls += 1;
            return self.state.host_serial;
        }
        pub fn result(self: *Self, role: Role, value: P.Result) !void {
            const kind = switch (value) {
                .returned => |v| std.meta.activeTag(v),
                .failed => |v| v.kind,
            };
            if (self.state.active_kind[@intFromEnum(role)] != kind) return error.CompactOrder;
            try self.emit(.result, role, value);
            self.state.active[@intFromEnum(role)] = 0;
            self.state.active_kind[@intFromEnum(role)] = null;
        }
        pub fn point(self: *Self, role: Role, domain: Domain, site: u8, edge: Edge, index: u64, generation: u64, value: u64) !void {
            const lane = @intFromEnum(role);
            const call_serial = self.state.active[lane];
            if (domain == .service and isScan(site)) {
                const expected_role: Role = if (site == @intFromEnum(ServiceSite.worker_scan)) .worker else .control;
                if (role != expected_role or index >= service_job_slots or generation != 0 or
                    (edge == .before and value != 0) or (edge == .after and value > 3)) return error.CompactPoint;
            }
            if (call_serial == 0 or self.state.local_points[lane] == max_points_per_operation or self.block_points == max_points_per_operation or self.state.points[0] + self.state.points[1] + self.state.points[2] >= max_expanded_points) return error.CompactPoint;
            self.state.points[lane] += 1;
            self.state.local_points[lane] += 1;
            self.block_points += 1;
            const actual: Point = .{ .sequence = self.state.points[lane], .operation = self.state.calls[lane], .ordinal = self.state.local_points[lane], .domain = domain, .site = site, .edge = edge, .index = index, .generation = generation, .value = value };
            try validPoint(actual);
            const compactable = domain == .service and isScan(site) and generation == 0 and index <= std.math.maxInt(u16);
            if (self.pending) |pending| {
                const before = pending.point;
                if (compactable and edge == .after and value <= 3 and pending.role == role and pending.call == call_serial and
                    before.site == site and before.index == index and before.sequence + 1 == actual.sequence and before.ordinal + 1 == actual.ordinal)
                {
                    self.pending = null;
                    if (self.scan) |scan| if (scan.role != role or scan.call != call_serial or scan.value.site != site or
                        scan.value.operation != actual.operation or scan.value.sequence + @as(u64, scan.value.pairs) * 2 != before.sequence or
                        scan.value.ordinal + @as(u64, scan.value.pairs) * 2 != before.ordinal or scan.value.first_slot + scan.value.pairs != index) try self.flush();
                    if (self.scan == null) self.scan = .{ .role = role, .call = call_serial, .value = .{ .sequence = before.sequence, .operation = before.operation, .ordinal = before.ordinal, .first_slot = @intCast(index), .pairs = 0, .states = 0, .site = site } };
                    const scan = &self.scan.?.value;
                    scan.states |= @as(u16, @intCast(value)) << @as(u4, @intCast(scan.pairs * 2));
                    scan.pairs += 1;
                    if (scan.pairs == 8) try self.flush();
                    return;
                }
                try self.flush();
            }
            if (compactable and edge == .before and value == 0) {
                self.pending = .{ .role = role, .call = call_serial, .point = actual };
                return;
            }
            try self.flush();
            try self.frame(.point, role, call_serial, actual);
        }
        pub fn terminal(self: *Self, value: P.Terminal) !void {
            try self.flush();
            if (!std.mem.allEqual(u64, &self.state.active, 0) or self.frames != 0) return error.CompactOrder;
            try self.frame(.terminal, .control, 0, value);
            self.state.closed = true;
        }
        pub fn finish(self: *Self) ![]const u8 {
            try self.flush();
            if (!std.mem.allEqual(u64, &self.state.active, 0) or self.frames == 0) return error.CompactOrder;
            const length = self.used + 32;
            std.mem.writeInt(u32, self.bytes[0..4], @intCast(length), .little);
            std.mem.writeInt(u64, self.bytes[4..12], self.state.block, .little);
            std.mem.writeInt(u32, self.bytes[12..16], self.frames, .little);
            @memcpy(self.bytes[self.used..][0..32], &hash(self.bytes[0..self.used]));
            self.used = length;
            if (self.expected) |expected| if (!std.mem.eql(u8, expected, self.bytes[0..length])) return error.CompactActualMismatch;
            return self.bytes[0..length];
        }
    };
}

comptime {
    @setEvalBranchQuota(50_000);
    if (codec.maxSize(Called) + frame_overhead > max_frame or codec.maxSize(Result) + frame_overhead > max_frame or
        codec.maxSize(Point) + frame_overhead > max_frame or codec.maxSize(Scan) + frame_overhead > max_frame or
        codec.maxSize(Terminal) + frame_overhead > max_frame) @compileError("compact frame budget changed");
}

fn lifecycleHeaderSample() Header {
    return .{
        .wire_version = 2,
        .scope = 2,
        .max_cuts = 2,
        .identity = .{ .session = @splat(1), .bank = @splat(2), .build = @splat(3), .sources = @splat(@splat(4)) },
        .compiled_bank_hash = @splat(5),
        .source_ids = .{ 11, 13, 17, 19 },
        .sample_rate = 48000,
        .quantum = 256,
        .channels = 2,
        .seed = 1,
        .context = 1,
        .context_kind = 1,
        .control_driver = 1,
        .service_profile_hash = f.rt.streaming.release_profile.hash(),
        .bank = std.mem.zeroes(values.BankRef),
        .bootstrap = std.mem.zeroes(Bootstrap),
    };
}

test "controlled lifecycle header is explicit opt in and retains the exact fixed layout" {
    const t = std.testing;
    var bytes: [header_bytes]u8 = undefined;
    var header = lifecycleHeaderSample();
    try encodeLifecycleHeader(header, &bytes);
    try t.expectEqualDeep(header, try decodeLifecycleHeader(&bytes));
    try t.expectEqual(@as(usize, 531), bytes.len);
    try t.expectError(error.CompactUnsupported, decodeHeader(&bytes));
    try t.expectError(error.CompactUnsupported, encodeHeader(header, &bytes));
    header.wire_version = 1;
    header.scope = 1;
    header.bank = .{ .context = 1, .index = 0, .incarnation = 1, .asset_generation = 1 };
    try encodeHeader(header, &bytes);
    try t.expectEqualDeep(header, try decodeHeader(&bytes));
    try t.expectError(error.CompactUnsupported, decodeLifecycleHeader(&bytes));
    try t.expectError(error.CompactUnsupported, encodeLifecycleHeader(header, &bytes));
}

test "controlled lifecycle header rejects every reserved native bootstrap field" {
    const t = std.testing;
    var bytes: [header_bytes]u8 = undefined;
    inline for (std.meta.fields(values.BankRef)) |field| {
        var invalid = lifecycleHeaderSample();
        @field(invalid.bank, field.name) = 1;
        try t.expectError(error.CompactReservedBootstrap, encodeLifecycleHeader(invalid, &bytes));
    }
    inline for (std.meta.fields(Bootstrap)) |field| {
        var invalid = lifecycleHeaderSample();
        @field(invalid.bootstrap, field.name) = if (field.type == bool) true else 1;
        try t.expectError(error.CompactReservedBootstrap, encodeLifecycleHeader(invalid, &bytes));
    }
    var invalid = lifecycleHeaderSample();
    invalid.wire_version = 1;
    try t.expectError(error.CompactUnsupported, encodeLifecycleHeader(invalid, &bytes));
    invalid = lifecycleHeaderSample();
    invalid.scope = 1;
    try t.expectError(error.CompactUnsupported, encodeLifecycleHeader(invalid, &bytes));
    // A resealed valid scalar is still not a permissible reserved field.
    invalid = lifecycleHeaderSample();
    invalid.bootstrap.next_job = 1;
    var enc: codec.Encoder = .{ .bytes = bytes[0 .. header_bytes - 32] };
    try enc.put(invalid);
    @memcpy(bytes[header_bytes - 32 ..], &hash(bytes[0 .. header_bytes - 32]));
    try t.expectError(error.CompactReservedBootstrap, decodeLifecycleHeader(&bytes));
}

test "controlled Service sites cover production initial-entry observers without renumbering" {
    const t = std.testing;
    try t.expectEqual(@as(u8, 58), serviceSite(.slot_guard_render_release));
    try t.expectEqual(@as(u8, 59), serviceSite(.initial_entry_consumed));
    try t.expectEqual(@as(u8, 60), serviceSite(.initial_entry_cancel));
    inline for (std.meta.fields(f.rt.streaming.stream.OfflineSite)) |field| {
        const mapped = serviceSite(@enumFromInt(field.value));
        try t.expectEqualStrings(field.name, @tagName(@as(ServiceSite, @enumFromInt(mapped))));
    }
}

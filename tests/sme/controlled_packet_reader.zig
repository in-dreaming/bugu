//! Bounded preflight for the private controlled-overlap packet candidate.
//! Decoded values guide real calls/raw inputs only. Result observations are
//! compared by the producer and are never injected as engine return values.
const std = @import("std");
pub const packet = @import("controlled_packet.zig");
const values = packet.values;
pub const CallGuide = CallGuideFor(.post_load);
pub const Guide = GuideFor(.post_load);
pub const LifecycleGuide = GuideFor(.lifecycle);
pub const LifecycleDecoder = DecoderFor(.lifecycle);
pub const Lifecycle = struct {
    pub const Guide = LifecycleGuide;
    pub const Decoder = LifecycleDecoder;
};
fn CallGuideFor(comptime scope: packet.Scope) type {
    return struct { serial: u64, value: packet.Namespace(scope).Call };
}
pub fn GuideFor(comptime scope: packet.Scope) type {
    const P = packet.Namespace(scope);
    return struct {
        calls: [packet.max_block_calls]CallGuideFor(scope) = undefined,
        call_count: usize = 0,
        main: P.Call = undefined, // Undefined only for a terminal-only block.
        main_serial: u64 = 0,
        raw_clocks: [2]packet.RawClock = undefined,
        clock_count: usize = 0,
        cuts: [2]u64 = .{ 0, 0 },
        cut_count: u8 = 0,
        ticket: ?values.Ticket = null,
        binding: ?packet.ControlBinding = null,
        main_failure: ?(if (scope == .post_load) values.Reason else P.Reason) = null,
        main_result: ?P.Result = null,
        terminal: ?P.Terminal = null,
        before: if (scope == .lifecycle) P.History else void = if (scope == .lifecycle) .{} else {},
        after: if (scope == .lifecycle) P.History else void = if (scope == .lifecycle) .{} else {},
        frames_required: bool = false,
        phase_before: packet.Lifecycle.LifecyclePhase = .initial,
        phase_after: packet.Lifecycle.LifecyclePhase = .initial,
    };
}

pub const Decoder = DecoderFor(.post_load);
pub fn DecoderFor(comptime scope: packet.Scope) type {
    const P = packet.Namespace(scope);
    const G = GuideFor(scope);
    return struct {
        const Self = @This();
        /// Initialize only from the matching explicitly validated scope header.
        header: packet.Header,
        state: P.State = .{},
        history: if (scope == .lifecycle) P.History else void = if (scope == .lifecycle) .{} else {},

        /// The state commits only after the complete block validates. A caller must
        /// abort preflight on any failure, not skip or synthesize an offending block.
        pub fn decodeBlock(self: *Self, bytes: []const u8) !G {
            // Scope is selected by the caller, never auto-detected from bytes.
            const version: u16 = if (scope == .post_load) 1 else 2;
            if (self.header.wire_version != version or self.header.scope != version) return error.CompactUnsupported;
            if (self.state.closed or !inactive(self.state)) return error.CompactOrder;
            if (bytes.len < packet.block_prefix + packet.frame_overhead + 32 or bytes.len > packet.block_capacity)
                return error.CompactBlockLength;
            if (std.mem.readInt(u32, bytes[0..4], .little) != bytes.len) return error.CompactBlockLength;
            if (self.state.block >= packet.max_calls + 1 or std.mem.readInt(u64, bytes[4..12], .little) != self.state.block + 1)
                return error.CompactOrder;
            const frame_count = std.mem.readInt(u32, bytes[12..16], .little);
            const body_end = bytes.len - 32;
            if (frame_count == 0 or frame_count > (body_end - packet.block_prefix) / packet.frame_overhead)
                return error.CompactFrameLength;
            if (!std.mem.eql(u8, bytes[body_end..], &packet.hash(bytes[0..body_end]))) return error.CompactHash;
            var next = self.state;
            next.block += 1;
            var guide: G = .{};
            var next_history = self.history;
            if (scope == .lifecycle) {
                guide.before = next_history;
                guide.phase_before = next_history.phase();
            }
            var active_calls: [3]?P.Call = @splat(null);
            var main_returned = false;
            var block_points: u64 = 0;
            var completed_attempt: u64 = 0;
            var completed_slot: u16 = 0;
            var offset: usize = packet.block_prefix;
            var frames: u32 = 0;
            while (offset < body_end) {
                if (body_end - offset < 2) return error.CompactFrameLength;
                const length = std.mem.readInt(u16, bytes[offset..][0..2], .little);
                if (length < packet.frame_overhead or length > packet.max_frame or length > body_end - offset)
                    return error.CompactFrameLength;
                const frame = try packet.decodeFrame(bytes[offset..][0..length]);
                if (next.wire_sequence >= packet.max_wire_frames or frame.sequence != next.wire_sequence + 1)
                    return error.CompactOrder;
                const lane = roleIndex(frame.role);
                if (frame.tag == .terminal) {
                    if (frame_count != 1 or frames != 0 or guide.call_count != 0 or frame.role != .control or frame.call != 0 or !inactive(next))
                        return error.CompactTerminal;
                    const terminal = try packet.decodePayload(P.Terminal, frame);
                    if (!std.meta.eql(terminal.wire_frames, next.wire_frames) or
                        !std.meta.eql(terminal.calls, next.calls) or !std.meta.eql(terminal.points, next.points)) return error.CompactTerminal;
                    if (scope == .lifecycle) {
                        try next_history.validateTerminal(terminal);
                    } else if (terminal.scope != 1 or terminal.lifecycle != 0 or !terminal.owner_destroyed or
                        !terminal.worker_joined or !terminal.provider_closed) return error.CompactTerminal;
                    guide.terminal = terminal;
                    next.closed = true;
                } else {
                    if (guide.terminal != null) return error.CompactTerminal;
                    switch (frame.tag) {
                        .call => {
                            const called = try packet.decodePayload(P.Called, frame);
                            try P.validateCall(called.value, self.header);
                            if (scope == .lifecycle) try next_history.validateCall(self.header, called.value);
                            if (P.roleFor(called.value) != frame.role or next.active[lane] != 0 or
                                next.active_kind[lane] != null or active_calls[lane] != null)
                                return error.CompactOrder;
                            if (next.host_serial >= packet.max_calls or guide.call_count >= packet.max_block_calls)
                                return error.CompactBudget;
                            if (frame.call != next.host_serial + 1 or called.operation != next.calls[lane] + 1)
                                return error.CompactOrder;
                            if (guide.call_count == 0) {
                                if ((scope == .post_load and maintenance(called.value)) or !inactive(next)) return error.CompactCall;
                                if (called.value == .render and called.value.render.anchor != 0) return error.CompactCall;
                                guide.main = called.value;
                                guide.main_serial = frame.call;
                                if (scope == .lifecycle) guide.frames_required = next_history.framesRequired(called.value);
                            } else if (!main_returned) {
                                if (guide.main != .tick or called.value != .render or frame.role != .render or
                                    next.active[roleIndex(.control)] != guide.main_serial or
                                    next.active_kind[roleIndex(.control)] != .tick)
                                    return error.CompactCall;
                                const render = called.value.render;
                                const tick = guide.main.tick;
                                if (render.anchor != 1 or render.parent != guide.main_serial or !tick.allow_cut or
                                    guide.cut_count >= tick.cut_limit or guide.cut_count >= self.header.max_cuts or guide.cut_count >= 2)
                                    return error.CompactAnchor;
                                if (guide.cut_count != 0 and render.occurrence <= guide.cuts[guide.cut_count - 1])
                                    return error.CompactAnchor;
                                guide.cuts[guide.cut_count] = render.occurrence;
                                guide.cut_count += 1;
                            } else {
                                // Lifecycle maintenance is an explicit main operation.
                                // Only v1 admits a post-main maintenance tail.
                                if (scope == .lifecycle) return error.CompactCall;
                                if (!maintenance(called.value) or !inactive(next)) return error.CompactCall;
                            }
                            next.host_serial += 1;
                            next.calls[lane] += 1;
                            next.local_points[lane] = 0;
                            next.active[lane] = frame.call;
                            next.active_kind[lane] = std.meta.activeTag(called.value);
                            active_calls[lane] = called.value;
                            guide.calls[guide.call_count] = .{ .serial = frame.call, .value = called.value };
                            guide.call_count += 1;
                        },
                        .result => {
                            const call = try requireActive(scope, next, active_calls, frame);
                            const result = try packet.decodePayload(P.Result, frame);
                            const result_kind = switch (result) {
                                .returned => |value| std.meta.activeTag(value),
                                .failed => |failure| failure.kind,
                            };
                            if (result_kind != std.meta.activeTag(call)) return error.CompactResult;
                            const is_main = frame.call == guide.main_serial;
                            if (is_main and (main_returned or activeOtherThan(next, lane))) return error.CompactOrder;
                            switch (result) {
                                .returned => |value| {
                                    if (scope == .post_load) try validateReturned(self.header, call, value);
                                    if (is_main) switch (value) {
                                        .start, .stop => |ticket| guide.ticket = if (scope == .post_load) ticket else ticket.ticket,
                                        else => {},
                                    };
                                },
                                .failed => |failure| {
                                    if (failure.reason == .success) return error.CompactResult;
                                    if (is_main) guide.main_failure = failure.reason;
                                },
                            }
                            if (scope == .lifecycle) try next_history.acceptResult(self.header, frame.call, call, result);
                            if (is_main) guide.main_result = result;
                            next.active[lane] = 0;
                            next.active_kind[lane] = null;
                            active_calls[lane] = null;
                            if (is_main) main_returned = true;
                        },
                        .raw_clock => {
                            const call = try requireActive(scope, next, active_calls, frame);
                            if (scope == .lifecycle and next_history.session == null) return error.CompactLifecycle;
                            if (call != .worker or frame.call != guide.main_serial or guide.clock_count >= 2)
                                return error.CompactClock;
                            const clock = try packet.decodePayload(packet.RawClock, frame);
                            if (clock.job == 0 or clock.error_code > 1) return error.CompactClock;
                            if (guide.clock_count == 0) {
                                if (clock.stage != .begin) return error.CompactClock;
                            } else if (clock.stage != .end or clock.job != guide.raw_clocks[0].job) return error.CompactClock;
                            guide.raw_clocks[guide.clock_count] = clock;
                            guide.clock_count += 1;
                        },
                        .scan => {
                            const call = try requireActive(scope, next, active_calls, frame);
                            if (scope == .lifecycle and (next_history.session == null or !P.permitsCovered(call))) return error.CompactLifecycle;
                            const scan = try packet.decodePayload(packet.Scan, frame);
                            try validateScan(scan, frame.role);
                            // before endpoints are exactly value=0, generation=0;
                            // after endpoints use the two bits for that read. No
                            // identity may be reconstructed from this compact form.
                            for (0..scan.pairs) |pair| {
                                const before = try scanPoint(scan, pair, .before);
                                try advancePoints(&next, lane, &block_points, before.sequence, before.operation, before.ordinal, 1);
                                const after = try scanPoint(scan, pair, .after);
                                try advancePoints(&next, lane, &block_points, after.sequence, after.operation, after.ordinal, 1);
                            }
                        },
                        .point => {
                            const call = try requireActive(scope, next, active_calls, frame);
                            if (scope == .lifecycle and (next_history.session == null or !P.permitsCovered(call))) return error.CompactLifecycle;
                            const point = try packet.decodePayload(packet.Point, frame);
                            try validatePoint(point, frame.role);
                            try advancePoints(&next, lane, &block_points, point.sequence, point.operation, point.ordinal, 1);
                        },
                        .control_binding => {
                            const call = try requireActive(scope, next, active_calls, frame);
                            if (!(if (scope == .lifecycle) P.isChronologyTick(call) else call == .tick) or frame.call != guide.main_serial or guide.binding != null)
                                return error.CompactBinding;
                            const binding = try packet.decodePayload(packet.ControlBinding, frame);
                            if (binding.chunk == 0 or binding.operation == 0 or binding.tick == 0 or
                                binding.first_record == 0 or binding.records == 0 or binding.bytes == 0)
                                return error.CompactBinding;
                            const binding_end = std.math.add(u64, binding.offset, binding.bytes) catch return error.CompactBinding;
                            if (binding_end > self.header.max_bytes) return error.CompactBinding;
                            _ = std.math.add(u64, binding.first_record, binding.records) catch return error.CompactBinding;
                            guide.binding = binding;
                        },
                        .completed_identity => {
                            const call = try requireActive(scope, next, active_calls, frame);
                            if (!(if (scope == .lifecycle) P.isChronologyTick(call) else call == .tick) or frame.call != guide.main_serial) return error.CompactIdentity;
                            const identity = try packet.decodePayload(packet.CompletedIdentity, frame);
                            try validateCompletedIdentity(identity);
                            if (identity.attempt < completed_attempt or
                                (identity.attempt == completed_attempt and identity.slot <= completed_slot)) return error.CompactIdentity;
                            completed_attempt = identity.attempt;
                            completed_slot = identity.slot;
                        },
                        .terminal => unreachable,
                    }
                }
                next.wire_sequence += 1;
                next.wire_frames[lane] += 1;
                frames += 1;
                if (frames > frame_count) return error.CompactFrameLength;
                offset += length;
            }
            if (offset != body_end or frames != frame_count or !inactive(next)) return error.CompactOrder;
            if (guide.terminal == null) {
                if (guide.call_count == 0 or !main_returned) return error.CompactOrder;
                if (guide.clock_count == 1 and guide.main_failure == null) return error.CompactClock;
                const chronology_tick = if (scope == .lifecycle) P.isChronologyTick(guide.main) else guide.main == .tick;
                if (chronology_tick and guide.main_failure == null and guide.binding == null) return error.CompactBinding;
                if (!chronology_tick and (guide.binding != null or guide.cut_count != 0)) return error.CompactBinding;
                if (scope == .lifecycle and guide.main == .cleanup_tick and guide.cut_count != 0) return error.CompactAnchor;
            }
            if (scope == .lifecycle) {
                guide.after = next_history;
                guide.phase_after = next_history.phase();
                self.history = next_history;
            }
            self.state = next;
            return guide;
        }
    };
}

// These are explicit protocol lanes C/W/R, not the C/R/W capture_order ordinals.
fn roleIndex(role: packet.Role) usize {
    return switch (role) {
        .control => 0,
        .worker => 1,
        .render => 2,
    };
}
fn inactive(state: anytype) bool {
    for (state.active, state.active_kind) |serial, kind| if (serial != 0 or kind != null) return false;
    return true;
}
fn activeOtherThan(state: anytype, lane: usize) bool {
    for (state.active, 0..) |serial, index| if (index != lane and serial != 0) return true;
    return false;
}
fn maintenance(call: anytype) bool {
    return switch (call) {
        .trace_drain, .receipt_poll, .snapshot => true,
        else => false,
    };
}
fn requireActive(comptime scope: packet.Scope, state: packet.Namespace(scope).State, active: [3]?packet.Namespace(scope).Call, frame: packet.Frame) !packet.Namespace(scope).Call {
    const P = packet.Namespace(scope);
    const lane = roleIndex(frame.role);
    if (frame.call == 0 or state.active[lane] != frame.call) return error.CompactOrder;
    const call = active[lane] orelse return error.CompactOrder;
    if (state.active_kind[lane] != std.meta.activeTag(call) or P.roleFor(call) != frame.role) return error.CompactOrder;
    return call;
}
const service_job_slots = packet.service_job_slots; // Exact release-profile scope bound, not the native generic maximum.
fn validateScan(scan: packet.Scan, role: packet.Role) !void {
    if (scan.pairs == 0 or scan.pairs > 8 or scan.identity_mask != 0 or
        @as(u32, scan.first_slot) + scan.pairs > service_job_slots) return error.CompactScan;
    // The two permitted sites are explicit wire codes, with no broad site-range
    // admission for a new endpoint compression recipe.
    switch (scan.site) {
        @intFromEnum(packet.ServiceSite.worker_scan) => if (role != .worker) return error.CompactScan,
        @intFromEnum(packet.ServiceSite.acceptance_scan) => if (role != .control) return error.CompactScan,
        else => return error.CompactScan,
    }
    if (scan.pairs < 8 and scan.states >> @as(u4, @intCast(scan.pairs * 2)) != 0) return error.CompactScan;
}
/// Reconstruct exactly one declared scan endpoint, with no native access.
/// The decoder first validates the scan and role, then validates both endpoints
/// against the shared expanded domain. Exposed for downstream finite witnesses.
pub fn scanPoint(scan: packet.Scan, pair: usize, edge: packet.Edge) !packet.Point {
    if (scan.pairs == 0 or scan.pairs > 8 or pair >= scan.pairs or scan.identity_mask != 0 or
        @as(u32, scan.first_slot) + scan.pairs > service_job_slots) return error.CompactScan;
    const delta = @as(u64, @intCast(pair)) * 2 + @as(u64, if (edge == .before) 0 else 1);
    return .{
        .sequence = std.math.add(u64, scan.sequence, delta) catch return error.CompactPoint,
        .operation = scan.operation,
        .ordinal = std.math.add(u64, scan.ordinal, delta) catch return error.CompactPoint,
        .domain = .service,
        .site = scan.site,
        .edge = edge,
        .index = @as(u64, scan.first_slot) + pair,
        .generation = 0,
        .value = if (edge == .before) 0 else (scan.states >> @as(u4, @intCast(pair * 2))) & 3,
    };
}
fn validatePoint(point: packet.Point, role: packet.Role) !void {
    switch (point.domain) {
        .service => {
            // std.meta.intToEnum rejects undeclared explicit wire site codes.
            const site = std.enums.fromInt(packet.ServiceSite, point.site) orelse return error.CompactPoint;
            if (site == .worker_scan or site == .acceptance_scan) {
                const expected: packet.Role = if (site == .worker_scan) .worker else .control;
                if (role != expected or point.index >= service_job_slots or point.generation != 0 or
                    (point.edge == .before and point.value != 0) or (point.edge == .after and point.value > 3)) return error.CompactPoint;
            }
        },
        .runtime => if (point.site != 0x3a and point.site != 0x3b) return error.CompactPoint,
    }
}
fn advancePoints(state: anytype, lane: usize, block_points: *u64, sequence: u64, operation: u64, ordinal: u64, count: u64) !void {
    if (count == 0 or state.active[lane] == 0 or sequence != state.points[lane] + 1 or
        operation != state.calls[lane] or ordinal != state.local_points[lane] + 1) return error.CompactPoint;
    if (count > packet.max_expanded_points - (state.points[0] + state.points[1] + state.points[2]) or
        count > packet.max_points_per_operation - state.local_points[lane] or
        count > packet.max_points_per_operation - block_points.*) return error.CompactBudget;
    state.points[lane] += count;
    state.local_points[lane] += count;
    block_points.* += count;
}
fn validateCompletedIdentity(identity: packet.CompletedIdentity) !void {
    if (identity.attempt == 0 or identity.slot >= service_job_slots or identity.handle_index >= packet.service_stream_slots or identity.job == 0 or
        identity.handle_generation == 0 or identity.asset_generation == 0 or identity.transport_epoch == 0) return error.CompactIdentity;
}
fn validateTicket(header: packet.Header, ticket: values.Ticket) !void {
    try ticket.validate();
    if (ticket.context != header.context or !std.meta.eql(ticket.bank, header.bank)) return error.CompactIdentity;
}
fn validateReturned(header: packet.Header, call: packet.Call, result: packet.ReturnValue) !void {
    switch (result) {
        .start, .stop => |ticket| try validateTicket(header, ticket),
        .worker => {},
        .tick => |outcome| {
            if (outcome.stop_deferred) |deferred| try validateTicket(header, deferred.ticket);
            if (outcome.cold_start_deferred) |deferred| try validateTicket(header, deferred.ticket);
        },
        .render => |samples| {
            const expected = @as(u64, call.render.frames) * call.render.channels;
            if (samples != expected) return error.CompactResult;
        },
        .trace_drain => |drain| {
            if (drain.batch.input_count > call.trace_drain.inputs or drain.batch.schedule_count > call.trace_drain.schedule)
                return error.CompactResult;
        },
        .receipt_poll => |receipt| if (receipt) |value| {
            try value.validate();
            try validateTicket(header, value.ticket);
        },
        .snapshot => |status| {
            if (status.version != 1 or status.context != header.context) return error.CompactResult;
            if (status.bank) |bank| if (!std.meta.eql(bank, header.bank)) return error.CompactIdentity;
        },
    }
}

test "controlled scan reconstructs exact endpoints and rejects masks and padding" {
    const t = std.testing;
    const scan: packet.Scan = .{
        .sequence = 101,
        .operation = 7,
        .ordinal = 51,
        .first_slot = 19,
        .pairs = 2,
        .site = @intFromEnum(packet.ServiceSite.worker_scan),
        .states = 1 | (3 << 2),
    };
    try validateScan(scan, .worker);
    const before = try scanPoint(scan, 1, .before);
    const after = try scanPoint(scan, 1, .after);
    try t.expectEqual(@as(u64, 103), before.sequence);
    try t.expectEqual(@as(u64, 53), before.ordinal);
    try t.expectEqual(@as(u64, 20), before.index);
    try t.expectEqual(@as(u64, 0), before.generation);
    try t.expectEqual(@as(u64, 0), before.value);
    try t.expectEqual(@as(u64, 104), after.sequence);
    try t.expectEqual(@as(u64, 54), after.ordinal);
    try t.expectEqual(@as(u64, 3), after.value);
    var invalid = scan;
    invalid.identity_mask = 1;
    try t.expectError(error.CompactScan, validateScan(invalid, .worker));
    invalid = scan;
    invalid.states |= 1 << 4;
    try t.expectError(error.CompactScan, validateScan(invalid, .worker));
    try t.expectError(error.CompactScan, validateScan(scan, .control));
    try t.expectError(error.CompactScan, scanPoint(scan, 2, .before));
}

test "controlled expanded coordinates remain independent from wire frames" {
    const t = std.testing;
    var state: packet.State = .{};
    state.active[1] = 99;
    state.calls[1] = 7;
    state.wire_sequence = 53;
    state.points[1] = 100;
    state.local_points[1] = 50;
    var block_points: u64 = 0;
    try advancePoints(&state, 1, &block_points, 101, 7, 51, 4);
    try t.expectEqual(@as(u64, 104), state.points[1]);
    try t.expectEqual(@as(u64, 54), state.local_points[1]);
    try t.expectEqual(@as(u64, 53), state.wire_sequence);
    try t.expectError(error.CompactPoint, advancePoints(&state, 1, &block_points, 105, 99, 55, 1));
    try t.expectError(error.CompactPoint, advancePoints(&state, 1, &block_points, 104, 7, 55, 1));
    state.local_points[1] = packet.max_points_per_operation;
    try t.expectError(error.CompactBudget, advancePoints(&state, 1, &block_points, 105, 7, packet.max_points_per_operation + 1, 1));
}

test "controlled scan chunks round trip every endpoint and preserve independent wire counts" {
    const t = std.testing;
    var storage: [8192]u8 = undefined;
    var buffer: packet.Buffer = .{ .bytes = &storage };
    try buffer.begin(null);
    _ = try buffer.beginCall(.{ .worker = .{} });
    for (0..10) |slot| {
        try buffer.point(.worker, .service, @intFromEnum(packet.ServiceSite.worker_scan), .before, slot, 0, 0);
        try buffer.point(.worker, .service, @intFromEnum(packet.ServiceSite.worker_scan), .after, slot, 0, slot % 4);
    }
    try buffer.point(.worker, .service, @intFromEnum(packet.ServiceSite.worker_idle), .before, 0, 0, 0);
    try buffer.point(.worker, .service, @intFromEnum(packet.ServiceSite.worker_idle), .after, 0, 0, 0);
    try buffer.result(.worker, .{ .returned = .{ .worker = false } });
    const bytes = try buffer.finish();
    // The test header is framing-only; this unit test claims no source binding.
    var header: packet.Header = std.mem.zeroes(packet.Header);
    header.wire_version = 1;
    header.scope = 1;
    header.max_cuts = 2;
    var decoder: Decoder = .{ .header = header };
    const guide = try decoder.decodeBlock(bytes);
    try t.expectEqual(@as(usize, 1), guide.call_count);
    try t.expectEqual(@as(u64, 22), decoder.state.points[1]);
    try t.expectEqual(@as(u64, 6), decoder.state.wire_sequence);
    try t.expectEqualDeep(buffer.state, decoder.state);
    var too_small: [64]u8 = undefined;
    var bounded: packet.Buffer = .{ .bytes = &too_small };
    try bounded.begin(null);
    try t.expectError(error.CompactBlockBudget, bounded.beginCall(.{ .worker = .{} }));
}

test "controlled scan and completed identity use exact release profile slot bounds" {
    const t = std.testing;
    var scan: packet.Scan = .{ .sequence = 1, .operation = 1, .ordinal = 1, .first_slot = 47, .pairs = 1, .site = @intFromEnum(packet.ServiceSite.acceptance_scan), .states = 3 };
    try validateScan(scan, .control);
    try validatePoint(try scanPoint(scan, 0, .after), .control);
    scan.first_slot = 48;
    try t.expectError(error.CompactScan, validateScan(scan, .control));
    var point: packet.Point = .{ .sequence = 1, .operation = 1, .ordinal = 1, .domain = .service, .site = @intFromEnum(packet.ServiceSite.acceptance_scan), .edge = .after, .index = 48, .generation = 0, .value = 3 };
    try t.expectError(error.CompactPoint, validatePoint(point, .control));
    point.index = 47;
    try validatePoint(point, .control);
    var identity: packet.CompletedIdentity = .{ .attempt = 1, .slot = 47, .job = 1, .handle_index = 47, .handle_generation = 1, .asset_generation = 1, .transport_epoch = 1 };
    try validateCompletedIdentity(identity);
    identity.slot = 48;
    try t.expectError(error.CompactIdentity, validateCompletedIdentity(identity));
    identity.slot = 47;
    identity.handle_index = 48;
    try t.expectError(error.CompactIdentity, validateCompletedIdentity(identity));
}

test "controlled post-load block decoder never accepts a lifecycle header" {
    const t = std.testing;
    var header: packet.Header = std.mem.zeroes(packet.Header);
    header.wire_version = 2;
    header.scope = 2;
    var decoder: Decoder = .{ .header = header };
    try t.expectError(error.CompactUnsupported, decoder.decodeBlock(&.{}));
    try t.expectEqualDeep(packet.State{}, decoder.state);
}

fn lifecycleUnitHeader() packet.Header {
    var header = std.mem.zeroes(packet.Header);
    header.wire_version = 2;
    header.scope = 2;
    header.context = 1;
    header.seed = 1;
    header.max_cuts = 2;
    header.max_bytes = packet.file_limit;
    return header;
}
fn lifecycleUnitMain(buffer: *packet.Lifecycle.Buffer, decoder: *LifecycleDecoder, call: packet.Lifecycle.Call, result: packet.Lifecycle.Result) !LifecycleGuide {
    try buffer.begin(null);
    _ = try buffer.beginCall(call);
    try buffer.result(packet.Lifecycle.roleFor(call), result);
    return decoder.decodeBlock(try buffer.finish());
}
test "controlled lifecycle packet preflight preserves failed candidate empty cleanup and exact references" {
    // Pure packet grammar fixture. No native return, readiness, handle or
    // capability is created by this structural unit test.
    const t = std.testing;
    const L = packet.Lifecycle;
    var storage: [8192]u8 = undefined;
    var buffer: L.Buffer = .{ .bytes = &storage };
    var decoder: LifecycleDecoder = .{ .header = lifecycleUnitHeader() };
    var guide = try lifecycleUnitMain(&buffer, &decoder, .{ .provider_create = .{ .recipe = 2 } }, .{ .returned = .{ .provider_create = .{
        .provider = 1,
        .counts = std.mem.zeroes(L.Counts),
    } } });
    try t.expectEqual(L.LifecyclePhase.initial, guide.phase_before);
    try t.expectEqual(L.LifecyclePhase.provider_created, guide.phase_after);
    try t.expect(!guide.frames_required);
    var v1_header = decoder.header;
    v1_header.wire_version = 1;
    v1_header.scope = 1;
    var v1: Decoder = .{ .header = v1_header };
    try t.expectError(error.InvalidEnum, v1.decodeBlock(buffer.bytes[0..buffer.used]));
    try t.expectEqualDeep(packet.State{}, v1.state);
    _ = try lifecycleUnitMain(&buffer, &decoder, .{ .owner_create = .{ .provider = 1 } }, .{ .returned = .{ .owner_create = .{
        .owner = 2,
        .recipe = 1,
        .context = 1,
        .seed = 1,
    } } });
    _ = try lifecycleUnitMain(&buffer, &decoder, .{ .quiescence_acquire = .{ .owner = 2, .purpose = .startup } }, .{ .returned = .{ .quiescence_acquire = .{
        .token = 3,
        .owner = 2,
        .incarnation = 1,
    } } });
    _ = try lifecycleUnitMain(&buffer, &decoder, .{ .session_register = .{ .owner = 2, .provider = 1, .token = 3 } }, .{ .returned = .{ .session_register = .{ .session = 4, .host = 4 } } });
    _ = try lifecycleUnitMain(&buffer, &decoder, .{ .worker_start = .{ .owner = 2 } }, .{ .returned = .worker_start });
    _ = try lifecycleUnitMain(&buffer, &decoder, .{ .load_submit = .{ .owner = 2, .provider = 1 } }, .{ .returned = .{ .load_submit = .{ .load = 6, .ticket = .{ .context = 1, .sequence = 1 } } } });
    guide = try lifecycleUnitMain(&buffer, &decoder, .{ .worker = .{} }, .{ .returned = .{ .worker = true } });
    try t.expect(!guide.frames_required);
    _ = try lifecycleUnitMain(&buffer, &decoder, .{ .load_poll = .{ .owner = 2, .load = 6 } }, .{ .returned = .{ .load_poll = .pending } });
    _ = try lifecycleUnitMain(&buffer, &decoder, .{ .worker = .{} }, .{ .returned = .{ .worker = true } });
    _ = try lifecycleUnitMain(&buffer, &decoder, .{ .load_poll = .{ .owner = 2, .load = 6 } }, .{ .returned = .{ .load_poll = .{ .failed = .source_unavailable } } });
    _ = try lifecycleUnitMain(&buffer, &decoder, .{ .load_ack = .{ .owner = 2, .load = 6 } }, .{ .returned = .load_ack });
    try t.expectError(error.CompactLifecycle, decoder.history.validateCall(decoder.header, .{ .post_load_milestone = .{ .owner = 2, .bank = 10 } }));
    _ = try lifecycleUnitMain(&buffer, &decoder, .{ .shutdown = .{ .owner = 2 } }, .{ .returned = .shutdown });
    _ = try lifecycleUnitMain(&buffer, &decoder, .{ .initial_cleanup_tick = .{ .owner = 2, .drain = @import("sme-stream-reload-fixture").rt.max_control_drain } }, .{ .returned = .{ .initial_cleanup_tick = 0 } });
    _ = try lifecycleUnitMain(&buffer, &decoder, .{ .initial_cleanup_tick = .{ .owner = 2, .drain = @import("sme-stream-reload-fixture").rt.max_control_drain } }, .{ .returned = .{ .initial_cleanup_tick = 0 } });
    _ = try lifecycleUnitMain(&buffer, &decoder, .{ .park = .{ .owner = 2 } }, .{ .returned = .{ .park = .{
        .park = 15,
        .host = 4,
        .sequence = 1,
        .begin_attempts = 2,
        .end_attempts = 2,
        .ack_end_attempts = 2,
    } } });
    _ = try lifecycleUnitMain(&buffer, &decoder, .{ .destroy_empty = .{ .owner = 2, .token = 3, .park = 15 } }, .{ .returned = .{ .destroy_empty = .{
        .destroyed = 16,
        .report = .{ .sample_leases = 0, .live_instances = 0 },
        .boundary = .{
            .owner_alive = false,
            .control_torn_down = null,
            .phase = .destroyed_empty,
            .capability_issued = false,
            .gate_stopped = false,
            .sealed_capability = null,
            .report = .{ .sample_leases = 0, .live_instances = 0 },
        },
    } } });
    _ = try lifecycleUnitMain(&buffer, &decoder, .{ .stop_join_empty = .{ .destroyed = 16 } }, .{ .returned = .{ .stop_join_empty = .{
        .thread_joined = true,
        .never_started = false,
        .worker_exited = true,
        .gate_stopped = true,
        .begin_attempts = 2,
        .end_attempts = 2,
        .ack_end_attempts = 2,
    } } });
    _ = try lifecycleUnitMain(&buffer, &decoder, .{ .quiescence_release = .{ .owner = 2, .token = 3 } }, .{ .returned = .quiescence_release });
    _ = try lifecycleUnitMain(&buffer, &decoder, .{ .host_release = .{ .owner = 2 } }, .{ .returned = .host_release });
    _ = try lifecycleUnitMain(&buffer, &decoder, .{ .provider_release = .{ .provider = 1 } }, .{ .returned = .{ .provider_release = .{
        .counts = .{ .open_attempts = 2, .read_attempts = 0, .close_attempts = 1, .opened = 1, .closed = 1, .live = 0 },
        .first_error = .unavailable,
    } } });
    var terminal: L.Terminal = std.mem.zeroInit(L.Terminal, .{ .branch = .empty });
    terminal.wire_frames = decoder.state.wire_frames;
    terminal.calls = decoder.state.calls;
    terminal.points = decoder.state.points;
    terminal.scope = 2;
    terminal.lifecycle = 1;
    terminal.owner_destroyed = true;
    terminal.worker_joined = true;
    terminal.provider_closed = true;
    terminal.branch = .empty;
    terminal.host_released = true;
    terminal.provider_released = true;
    terminal.startup_released = true;
    try buffer.begin(null);
    try buffer.terminal(terminal);
    guide = try decoder.decodeBlock(try buffer.finish());
    try t.expect(guide.terminal != null and decoder.state.closed);
    try t.expectEqualDeep(buffer.state, decoder.state);
}
test "controlled lifecycle constructor has no covered endpoints and failed blocks do not commit" {
    const t = std.testing;
    const L = packet.Lifecycle;
    var storage: [8192]u8 = undefined;
    var buffer: L.Buffer = .{ .bytes = &storage };
    try buffer.begin(null);
    _ = try buffer.beginCall(.{ .provider_create = .{} });
    try buffer.point(.control, .service, @intFromEnum(packet.ServiceSite.worker_idle), .before, 0, 0, 0);
    try buffer.result(.control, .{ .returned = .{ .provider_create = .{ .provider = 1, .counts = std.mem.zeroes(L.Counts) } } });
    var decoder: LifecycleDecoder = .{ .header = lifecycleUnitHeader() };
    try t.expectError(error.CompactLifecycle, decoder.decodeBlock(try buffer.finish()));
    try t.expectEqualDeep(L.State{}, decoder.state);
    try t.expectEqualDeep(L.History{}, decoder.history);
}
test "controlled lifecycle result extension never widens v1 error decoding" {
    const t = std.testing;
    var bytes: [packet.max_frame]u8 = undefined;
    var encoder: packet.codec.Encoder = .{ .bytes = &bytes };
    const result: packet.Lifecycle.Result = .{ .failed = .{ .kind = .worker, .reason = .source_close_failed } };
    try encoder.put(result);
    var decoder: packet.codec.Decoder = .{ .bytes = bytes[0..encoder.offset] };
    try t.expectError(error.InvalidEnum, decoder.get(packet.Result));
}

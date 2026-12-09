//! Synthetic container/source and real public-grammar tests ONLY. These are
//! not owner replay, decoder, schedule recomputation or PCM qualification.
//! Integration prerequisite: PublicReplayV1.ChunkSource exports the new module.
const std = @import("std");
const trace = @import("sme-trace");
const public = @import("music").PublicReplayV1;
const reader = public.ChunkSource;
const c = trace.chunks;
const s = trace.schema;
const t = std.testing;

fn identity() c.Identity {
    return .{ .compiler_version = 1, .algorithm_version = 1, .bank_content_hash = @splat(0x11), .profile = 1, .seed = 7, .initial_state_hash = @splat(0x22), .sample_rate = 48000, .quantum_frames = 256, .bank_major = 1, .bank_minor = 0, .bank_build_id = 1, .generation = 1, .capacity_profile_hash = @splat(0x33) };
}
fn limits() reader.Limits {
    return .{ .container = .{ .max_total_inputs = 20_000, .max_total_schedule = 20_000, .max_frames = 30_000, .max_total_bytes = 4_000_000, .max_frame_payload_bytes = 1024 }, .max_read_calls = 4_000_001, .max_parser_calls = 4_030_000, .max_record_visits = 40_000, .max_operation_records = 8, .max_operations = 20_000, .max_rendered_frames = 1_000_000 };
}
const Buffers = struct {
    io: [37]u8 = undefined,
    payload: [1024]u8 = undefined,
    fn scratch(self: *Buffers) reader.Scratch {
        return .{ .io = &self.io, .payload = &self.payload };
    }
};
const Memory = struct {
    const Mode = enum { normal, overreport, fail, premature_eof };
    bytes: []const u8,
    max_read: usize = std.math.maxInt(usize),
    calls: u64 = 0,
    mode: Mode = .normal,
    fn source(self: *Memory) reader.ImmutableSource {
        return .{ .context = self, .byte_length = @intCast(self.bytes.len), .read_at = readAt };
    }
    fn readAt(context: *anyopaque, offset: u64, buffer: []u8) anyerror!usize {
        const self: *Memory = @ptrCast(@alignCast(context));
        self.calls += 1;
        switch (self.mode) {
            .overreport => return buffer.len + 1,
            .fail => return error.TestSourceFailure,
            .premature_eof => return 0,
            .normal => {},
        }
        if (offset >= self.bytes.len) return 0;
        const start: usize = @intCast(offset);
        const n = @min(buffer.len, self.max_read, self.bytes.len - start);
        @memcpy(buffer[0..n], self.bytes[start..][0..n]);
        return n;
    }
};

// Fixed finite source backing is a test fixture, not production trace storage.
// Heap-own the one fixed fixture to avoid depending on the test stack limit.
const Fixture = struct {
    bytes: [2 * 1024 * 1024]u8 = undefined,
    len: usize = 0,
    terminal_offset: usize = 0,
    encoder: c.Encoder,
    header: [c.frame_header_bytes]u8 = undefined,
    payload: [1024]u8 = undefined,
    tick: u64 = 0,
    frame: u64 = 0,
    call: u64 = 0,
    order: u64 = 0,
    fn create(profile: s.RuntimeProfile) !*Fixture {
        const f = try t.allocator.create(Fixture);
        errdefer t.allocator.destroy(f);
        const p = try c.Preamble.init(identity(), profile, @splat(0x44));
        f.* = .{ .encoder = try c.Encoder.init(p) };
        var prefix: [c.preamble_bytes]u8 = undefined;
        f.append(try c.encodePreamble(&prefix, p));
        return f;
    }
    fn append(self: *Fixture, bytes: []const u8) void {
        std.debug.assert(bytes.len <= self.bytes.len - self.len);
        @memcpy(self.bytes[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }
    fn appendFrame(self: *Fixture, value: c.EncodedFrame) void {
        self.append(value.header);
        self.append(value.payload);
    }
    fn input(self: *Fixture, payload: s.InputPayload) s.Input {
        const result: s.Input = .{ .position = .{ .control_tick = self.tick, .accepted_control_frame = self.frame, .input_order = self.order }, .payload = payload };
        self.order += 1;
        return result;
    }
    fn fact(self: *Fixture, payload: s.InputPayload) !void {
        const row = self.input(payload);
        self.appendFrame(try self.encoder.encodeData(&self.header, &self.payload, &.{row}, &.{}));
    }
    fn stepInput(self: *Fixture, kind: s.RuntimeStepKind, frames: u32) s.Input {
        return self.input(.{ .runtime_step = .{ .profile = self.encoder.preamble.runtime_profile, .kind = kind, .context = 1, .frame_count = if (kind == .render) frames else 0, .control_limit = if (kind == .control_tick) 32 else 0, .render_call_sequence = self.call, .render_gate = 0, .next_command_sequence = 1, .next_request_id = 1 } });
    }
    fn step(self: *Fixture, kind: s.RuntimeStepKind, frames: u32) !void {
        const row = self.stepInput(kind, frames);
        self.appendFrame(try self.encoder.encodeData(&self.header, &self.payload, &.{row}, &.{}));
        if (kind == .control_tick) self.tick += 1;
        if (kind == .render) {
            self.frame += frames;
            self.call += 2;
        }
    }
    fn schedule(self: *Fixture, index: u64) !void {
        const row = scheduleValue(index);
        self.appendFrame(try self.encoder.encodeData(&self.header, &self.payload, &.{}, &.{row}));
    }
    fn finish(self: *Fixture) !void {
        const end = self.stepInput(.end, 0);
        const total = self.encoder.input_total + 1;
        const terminal: c.Terminal = .{ .status = .complete, .total_inputs = total, .total_schedule = self.encoder.schedule_total, .data_chunk_count = self.encoder.next_sequence, .final_control_tick = self.tick, .final_control_frame = self.frame, .final_render_call_sequence = self.call, .attempted_input_frontier = total, .attempted_schedule_frontier = self.encoder.schedule_total };
        self.terminal_offset = self.len;
        self.appendFrame(try self.encoder.encodeTerminal(&self.header, &self.payload, terminal, end));
    }
    fn slice(self: *const Fixture) []const u8 {
        return self.bytes[0..self.len];
    }
};
fn scheduleValue(index: u64) s.ScheduleEntry {
    return .{ .event = .{ .kind = .published, .context = 1, .transport_epoch = 1, .asset_generation = 1, .sequence = index, .observed_render_frame = 100 - index } };
}
fn worker() s.InputPayload {
    return .{ .worker = .{ .job = 1, .asset = 1, .generation = 1, .transport_epoch = 1, .operation = .decode, .state = .ready, .pcm_start = 0, .pcm_end = 64, .available_frames = 64, .channel_count = 2, .content_hash = @splat(4), .readiness_version = 1, .failure_code = 0, .group = 0, .layer = 0, .loop_epoch = 0, .target_cursor = 0, .realize_frame = 0, .job_descriptor_hash = @splat(5) } };
}
fn ordinary(f: *Fixture, renders: usize, frames: u32, request_payload: s.RequestPayload) !void {
    try f.step(.begin, 0);
    try f.step(.control_tick, 0);
    try f.fact(.{ .request = .{ .request_id = 1, .producer = 1, .producer_order = 1, .context = 1, .payload = request_payload } });
    try f.fact(worker());
    try f.schedule(0);
    for (0..renders) |_| try f.step(.render, frames);
    try f.step(.control_tick, 0);
    // Delayed collection: this original Position can be arbitrarily later than
    // the early gate/frame. It is grammar evidence, not injected live admission.
    try f.fact(.{ .admission = .{ .batch_id = 1, .content_hash = @splat(3), .kind = .stream_visibility, .gate = 1, .frame = 0, .commit_horizon = 16, .gate_order = 0, .disposition = .admitted } });
    try f.schedule(1);
    try f.finish();
}
const set_state: s.RequestPayload = .{ .set_state = .{ .state = 1, .priority = 0 } };

test "chunk source complete preflight and independent groups schedule visibility preserve ordinals" {
    const f = try Fixture.create(.stream_serial_v1);
    defer t.allocator.destroy(f);
    try ordinary(f, 9, 16, set_state);
    var memory: Memory = .{ .bytes = f.slice(), .max_read = 7 };
    var pre: Buffers = .{};
    const prepared = try reader.preflight(memory.source(), pre.scratch(), limits());
    try t.expectEqual(reader.EvidenceTier.complete_container_and_public_grammar_only, prepared.evidence_tier);
    try t.expectEqual(@as(u64, 16), prepared.framing.total_inputs);
    try t.expectEqual(@as(u64, 2), prepared.framing.total_schedule);
    try t.expectEqual(@as(u64, 13), prepared.total_operations);
    try t.expectEqual(@as(u64, 144), prepared.rendered_frames);
    try t.expectEqual(@as(usize, 3), prepared.required_group_records);
    try t.expectEqual(@as(u64, f.len), prepared.framing.total_bytes);
    var main: Buffers = .{};
    var schedule: Buffers = .{};
    var visibility: Buffers = .{};
    var group_storage: [3]trace.Input = undefined;
    var groups = try reader.GroupCursor.init(&prepared, main.scratch(), &group_storage);
    var rows = try reader.ScheduleCursor.init(&prepared, schedule.scratch());
    var gates = try reader.VisibilityCursor.init(&prepared, visibility.scratch());
    // Fetch far-future collection BEFORE advancing the main input cursor.
    const gate = (try gates.next()).?;
    try t.expectEqual(@as(u64, 14), gate.ordinal);
    try t.expectEqual(@as(u64, 144), gate.value.position.accepted_control_frame);
    try t.expectEqual(@as(u64, 0), gate.value.payload.admission.frame);
    try t.expectEqual(@as(u64, 0), groups.groups);
    try gates.requireExhausted();
    const begin = (try groups.next()).?;
    try t.expectEqual(@as(u64, 0), begin.input_begin);
    try t.expectEqual(s.RuntimeStepKind.begin, begin.marker().payload.runtime_step.kind);
    try t.expectEqual(@as(usize, 0), begin.facts().len);
    const tick = (try groups.next()).?;
    try t.expectEqual(@as(u64, 1), tick.input_begin);
    try t.expectEqual(@as(usize, 3), tick.records.len);
    try t.expect(tick.facts()[0].payload == .request and tick.facts()[1].payload == .worker);
    for (0..2) |index| {
        const row = (try rows.next()).?;
        try t.expectEqual(@as(u64, @intCast(index)), row.ordinal);
        try t.expectEqualDeep(scheduleValue(@intCast(index)), row.value);
    }
    try rows.requireExhausted();
    while (try groups.next()) |_| {}
    try groups.requireExhausted();
    try t.expectEqual(prepared.total_operations, groups.groups);
}

test "chunk source one byte reads and arbitrary source fragmentation leave grammar intact" {
    const f = try Fixture.create(.stream_serial_v1);
    defer t.allocator.destroy(f);
    try ordinary(f, 2, 16, set_state);
    var memory: Memory = .{ .bytes = f.slice() };
    for (1..41) |width| {
        memory.max_read = width;
        var buffers: Buffers = .{};
        const prepared = try reader.preflight(memory.source(), buffers.scratch(), limits());
        var inputs = try reader.InputCursor.init(&prepared, buffers.scratch());
        var decoded: [16]trace.Input = undefined;
        var count: usize = 0;
        while (try inputs.next()) |row| {
            try t.expectEqual(@as(u64, @intCast(count)), row.ordinal);
            decoded[count] = row.value;
            count += 1;
        }
        try public.validate(decoded[0..count]);
        try inputs.requireExhausted();
    }
}

test "chunk source long delayed visibility crosses 4096 inputs with fixed cursor scratch" {
    const f = try Fixture.create(.stream_serial_v1);
    defer t.allocator.destroy(f);
    try ordinary(f, 4200, 16, set_state);
    var memory: Memory = .{ .bytes = f.slice() };
    var buffers: Buffers = .{};
    var bounded = limits();
    bounded.max_conservative_operation_burst_records = 1016;
    const prepared = try reader.preflight(memory.source(), buffers.scratch(), bounded);
    try t.expect(prepared.framing.total_inputs > 4096);
    try t.expect(prepared.conservative_operation_burst_records <= 1016);
    var main_buffers: Buffers = .{};
    var visibility_buffers: Buffers = .{};
    var group_storage: [3]trace.Input = undefined;
    var main = try reader.GroupCursor.init(&prepared, main_buffers.scratch(), &group_storage);
    var visibility = try reader.VisibilityCursor.init(&prepared, visibility_buffers.scratch());
    try t.expectEqual(@as(u64, 4205), (try visibility.next()).?.ordinal);
    try visibility.requireExhausted();
    var groups: u64 = 0;
    while (try main.next()) |group| {
        try t.expect(group.records.len <= 3);
        groups += 1;
    }
    try t.expectEqual(@as(u64, 4204), groups);
    try main.requireExhausted();
}

test "chunk source rejects every truncated prefix and requires actual EOF after seal" {
    const f = try Fixture.create(.stream_serial_v1);
    defer t.allocator.destroy(f);
    try f.step(.begin, 0);
    try f.finish();
    var buffers: Buffers = .{};
    for (0..f.len) |length| {
        var memory: Memory = .{ .bytes = f.bytes[0..length] };
        if (reader.preflight(memory.source(), buffers.scratch(), limits())) |_| return error.AcceptedTruncation else |_| {}
    }
    var memory: Memory = .{ .bytes = f.slice() };
    _ = try reader.preflight(memory.source(), buffers.scratch(), limits());
    var declared = memory.source();
    declared.byte_length -= 1;
    try t.expectError(error.SourceLengthMismatch, reader.preflight(declared, buffers.scratch(), limits()));
    declared.byte_length += 2;
    try t.expectError(error.Truncated, reader.preflight(declared, buffers.scratch(), limits()));
    f.append(&.{0});
    memory.bytes = f.slice();
    try t.expectError(error.TrailingBytes, reader.preflight(memory.source(), buffers.scratch(), limits()));
}

test "chunk source refuses oversized operation unsupported old request profile 3 and quantum" {
    const f = try Fixture.create(.stream_serial_v1);
    defer t.allocator.destroy(f);
    try ordinary(f, 1, 16, set_state);
    var memory: Memory = .{ .bytes = f.slice() };
    var buffers: Buffers = .{};
    var bounded = limits();
    bounded.max_operation_records = 2;
    try t.expectError(error.OperationTooLarge, reader.preflight(memory.source(), buffers.scratch(), bounded));
    const prepared = try reader.preflight(memory.source(), buffers.scratch(), limits());
    var too_small: [2]trace.Input = undefined;
    try t.expectError(error.InvalidLimits, reader.GroupCursor.init(&prepared, buffers.scratch(), &too_small));
    const paused = try Fixture.create(.stream_serial_v1);
    defer t.allocator.destroy(paused);
    try ordinary(paused, 1, 16, .pause);
    memory.bytes = paused.slice();
    try t.expectError(error.UnsupportedOperation, reader.preflight(memory.source(), buffers.scratch(), limits()));
    const direct = try Fixture.create(.stream_direct_state_serial_v1);
    defer t.allocator.destroy(direct);
    try direct.step(.begin, 0);
    try direct.finish();
    memory.bytes = direct.slice();
    try t.expectError(error.UnsupportedProfile, reader.preflight(memory.source(), buffers.scratch(), limits()));
    const quantum = try Fixture.create(.stream_serial_v1);
    defer t.allocator.destroy(quantum);
    try ordinary(quantum, 1, 257, set_state);
    memory.bytes = quantum.slice();
    try t.expectError(error.InvalidEvent, reader.preflight(memory.source(), buffers.scratch(), limits()));
}

test "chunk source finite work caps include parser scans records operations render frames and EOF probe" {
    const f = try Fixture.create(.stream_serial_v1);
    defer t.allocator.destroy(f);
    try ordinary(f, 1, 16, set_state);
    var memory: Memory = .{ .bytes = f.slice(), .max_read = 11 };
    var buffers: Buffers = .{};
    const prepared = try reader.preflight(memory.source(), buffers.scratch(), limits());
    var exact = limits();
    exact.max_read_calls = prepared.preflight_work.read_calls;
    exact.max_parser_calls = prepared.preflight_work.parser_calls;
    exact.max_record_visits = prepared.preflight_work.record_visits;
    exact.max_operations = prepared.total_operations;
    exact.max_rendered_frames = prepared.rendered_frames;
    _ = try reader.preflight(memory.source(), buffers.scratch(), exact);
    inline for (.{ "max_read_calls", "max_parser_calls", "max_record_visits", "max_operations", "max_rendered_frames" }) |field| {
        var short = exact;
        @field(short, field) -= 1;
        try t.expectError(error.WorkLimit, reader.preflight(memory.source(), buffers.scratch(), short));
    }
    var short = exact;
    short.container.max_total_bytes = @intCast(f.len - 1);
    try t.expectError(error.WorkLimit, reader.preflight(memory.source(), buffers.scratch(), short));
    try t.expectError(error.InvalidLimits, reader.preflight(memory.source(), .{ .io = &buffers.io, .payload = &buffers.io }, limits()));
}

test "chunk source errors poison cursor and all filtered exhaustion checks reject leftover rows" {
    const f = try Fixture.create(.stream_serial_v1);
    defer t.allocator.destroy(f);
    try ordinary(f, 1, 16, set_state);
    var memory: Memory = .{ .bytes = f.slice() };
    var buffers: Buffers = .{};
    const prepared = try reader.preflight(memory.source(), buffers.scratch(), limits());
    inline for (.{ reader.InputCursor, reader.ScheduleCursor, reader.VisibilityCursor }) |T| {
        var cursor = try T.init(&prepared, buffers.scratch());
        try t.expectError(error.UnconsumedRecords, cursor.requireExhausted());
        try t.expectError(error.InvalidState, cursor.next());
    }
    var group_storage: [3]trace.Input = undefined;
    var groups = try reader.GroupCursor.init(&prepared, buffers.scratch(), &group_storage);
    try t.expectError(error.UnconsumedRecords, groups.requireExhausted());
    try t.expectError(error.InvalidState, groups.next());
    inline for (.{ .{ Memory.Mode.overreport, error.InvalidSource }, .{ Memory.Mode.fail, error.TestSourceFailure }, .{ Memory.Mode.premature_eof, error.Truncated } }) |case| {
        memory.mode = case[0];
        var cursor = try reader.InputCursor.init(&prepared, buffers.scratch());
        try t.expectError(case[1], cursor.next());
        memory.mode = .normal;
        try t.expectError(error.InvalidState, cursor.next());
    }
}

test "chunk source rereads integrity and terminal pin without claiming mutable source safety" {
    const original = try Fixture.create(.stream_serial_v1);
    defer t.allocator.destroy(original);
    try ordinary(original, 1, 16, set_state);
    var memory: Memory = .{ .bytes = original.slice() };
    var buffers: Buffers = .{};
    const prepared = try reader.preflight(memory.source(), buffers.scratch(), limits());
    // Deliberately break the documented lease to exercise corruption detection.
    // This negative test does not turn an arbitrary mutable source into a lease.
    const byte = c.preamble_bytes + c.frame_header_bytes + 4;
    original.bytes[byte] ^= 1;
    var corrupt = try reader.InputCursor.init(&prepared, buffers.scratch());
    try t.expectError(error.HashMismatch, corrupt.next());
    original.bytes[byte] ^= 1;
    const changed = try Fixture.create(.stream_serial_v1);
    defer t.allocator.destroy(changed);
    try ordinary(changed, 1, 16, .{ .set_state = .{ .state = 2, .priority = 0 } });
    try t.expectEqual(original.len, changed.len);
    memory.bytes = changed.slice();
    var changed_cursor = try reader.InputCursor.init(&prepared, buffers.scratch());
    var detected = false;
    while (changed_cursor.next()) |row| {
        if (row == null) break;
    } else |err| {
        try t.expect(err == error.SourceChanged);
        detected = true;
    }
    try t.expect(detected);
    try t.expectError(error.InvalidState, changed_cursor.next());
}

test "chunk source minimal complete recording has empty schedule and visibility streams" {
    const f = try Fixture.create(.stream_serial_v1);
    defer t.allocator.destroy(f);
    try f.step(.begin, 0);
    try f.finish();
    var memory: Memory = .{ .bytes = f.slice() };
    var buffers: Buffers = .{};
    var bounded = limits();
    bounded.max_operation_records = 1;
    bounded.max_rendered_frames = 0;
    bounded.max_conservative_operation_burst_records = 1;
    const prepared = try reader.preflight(memory.source(), buffers.scratch(), bounded);
    try t.expectEqual(@as(u64, 0), prepared.total_visibility);
    // Begin occupies one data record; the genuine end is in the reserved
    // terminal cell and adds neither an input nor schedules to the data burst.
    try t.expectEqual(@as(u64, 1), prepared.conservative_operation_burst_records);
    var schedule = try reader.ScheduleCursor.init(&prepared, buffers.scratch());
    try schedule.requireExhausted();
    var visibility = try reader.VisibilityCursor.init(&prepared, buffers.scratch());
    try visibility.requireExhausted();
    var storage: [1]trace.Input = undefined;
    var groups = try reader.GroupCursor.init(&prepared, buffers.scratch(), &storage);
    _ = (try groups.next()).?;
    const end = (try groups.next()).?;
    try t.expectEqual(s.RuntimeStepKind.end, end.marker().payload.runtime_step.kind);
    try t.expect(groups.done);
    try groups.requireExhausted();
}

test "chunk source framing success cannot replace public grammar or failed terminal status" {
    const malformed = try Fixture.create(.stream_serial_v1);
    defer t.allocator.destroy(malformed);
    try malformed.step(.begin, 0);
    try malformed.fact(.{ .request = .{ .request_id = 1, .producer = 1, .producer_order = 1, .context = 1, .payload = set_state } });
    try malformed.finish();
    var memory: Memory = .{ .bytes = malformed.slice() };
    var buffers: Buffers = .{};
    try t.expectError(error.InvalidOrder, reader.preflight(memory.source(), buffers.scratch(), limits()));
    const failed = try Fixture.create(.stream_serial_v1);
    defer t.allocator.destroy(failed);
    try failed.step(.begin, 0);
    const terminal: c.Terminal = .{ .status = .recorder_failed, .reason = .capacity_exhausted, .total_inputs = failed.encoder.input_total, .total_schedule = 0, .data_chunk_count = failed.encoder.next_sequence, .final_control_tick = 0, .final_control_frame = 0, .final_render_call_sequence = 0, .attempted_input_frontier = failed.encoder.input_total + 1, .attempted_schedule_frontier = 0 };
    failed.appendFrame(try failed.encoder.encodeTerminal(&failed.header, &failed.payload, terminal, null));
    memory.bytes = failed.slice();
    try t.expectError(error.RecorderIncomplete, reader.preflight(memory.source(), buffers.scratch(), limits()));
}

// Packed transport deliberately differs from semantic operation grouping:
// A: begin, tick, request + two schedule rows
// B: worker, command admission, render + one schedule row
// C: render, tick, visibility #1 + one schedule row
// D: visibility #2 + two schedule rows
// E: terminal end
// The first tick group spans A/B; the second spans C/D. A/B/C each contain
// multiple input records, and all four data frames mix both record channels.
const PackedExpected = struct {
    inputs: [11]trace.Input,
    schedule: [6]trace.ScheduleEntry,
};
const PackedBuffers = struct {
    io: [4096]u8 = undefined,
    payload: [4096]u8 = undefined,
    fn scratch(self: *PackedBuffers) reader.Scratch {
        return .{ .io = &self.io, .payload = &self.payload };
    }
};
fn packedLimits() reader.Limits {
    var result = limits();
    result.container.max_frame_payload_bytes = 4096;
    return result;
}
fn packedStep(f: *Fixture, kind: s.RuntimeStepKind, frames: u32) trace.Input {
    const row = f.stepInput(kind, frames);
    if (kind == .control_tick) f.tick += 1;
    if (kind == .render) {
        f.frame += frames;
        f.call += 2;
    }
    return row;
}
fn packedFixture(f: *Fixture) !PackedExpected {
    var result: PackedExpected = undefined;
    result.inputs[0] = packedStep(f, .begin, 0);
    result.inputs[1] = packedStep(f, .control_tick, 0);
    result.inputs[2] = f.input(.{ .request = .{ .request_id = 1, .producer = 1, .producer_order = 1, .context = 1, .payload = set_state } });
    result.inputs[3] = f.input(worker());
    result.inputs[4] = f.input(.{ .admission = .{ .batch_id = 1, .content_hash = @splat(3), .kind = .commands, .gate = 1, .frame = 0, .commit_horizon = 16, .gate_order = 0, .disposition = .admitted } });
    result.inputs[5] = packedStep(f, .render, 16);
    result.inputs[6] = packedStep(f, .render, 16);
    result.inputs[7] = packedStep(f, .control_tick, 0);
    for (0..2) |index| result.inputs[8 + index] = f.input(.{ .admission = .{ .batch_id = 2 + @as(u64, @intCast(index)), .content_hash = @splat(4), .kind = .stream_visibility, .gate = 2, .frame = 16, .commit_horizon = 32, .gate_order = @intCast(index), .disposition = .admitted } });
    result.inputs[10] = packedStep(f, .end, 0);
    for (&result.schedule, 0..) |*row, index| row.* = scheduleValue(@intCast(index));
    // Exercise the unchanged real grammar before packing; packing must not
    // change input order or conflate canonical schedule retention with Position.
    try public.validate(&result.inputs);
    var payload: [4096]u8 = undefined;
    const input_cuts = [_]usize{ 0, 3, 6, 9, 10 };
    const schedule_cuts = [_]usize{ 0, 2, 3, 4, 6 };
    for (0..4) |index| f.appendFrame(try f.encoder.encodeData(&f.header, &payload, result.inputs[input_cuts[index]..input_cuts[index + 1]], result.schedule[schedule_cuts[index]..schedule_cuts[index + 1]]));
    const total = f.encoder.input_total + 1;
    const terminal: c.Terminal = .{ .status = .complete, .total_inputs = total, .total_schedule = f.encoder.schedule_total, .data_chunk_count = f.encoder.next_sequence, .final_control_tick = f.tick, .final_control_frame = f.frame, .final_render_call_sequence = f.call, .attempted_input_frontier = total, .attempted_schedule_frontier = f.encoder.schedule_total };
    f.terminal_offset = f.len;
    f.appendFrame(try f.encoder.encodeTerminal(&f.header, &payload, terminal, result.inputs[10]));
    return result;
}

test "chunk source packed mixed frames preserve every canonical iterator row and channel range" {
    const f = try Fixture.create(.stream_serial_v1);
    defer t.allocator.destroy(f);
    const expected = try packedFixture(f);
    var payload: [4096]u8 = undefined;
    var validator = try c.Validator.init(&payload, packedLimits().container);
    const input_counts = [_]u32{ 3, 3, 3, 1, 1 };
    const schedule_counts = [_]u32{ 2, 1, 1, 2, 0 };
    var source_offset: usize = 0;
    var input_index: usize = 0;
    var schedule_index: usize = 0;
    var frame_index: usize = 0;
    while (source_offset < f.len) {
        const fed = try validator.feed(f.bytes[source_offset..f.len]);
        try t.expect(fed.consumed != 0);
        source_offset += fed.consumed;
        if (fed.frame) |frame| {
            try t.expect(frame_index < input_counts.len);
            try t.expectEqual(@as(u64, @intCast(frame_index)), frame.header.chunk_sequence);
            try t.expectEqual(@as(u64, @intCast(input_index)), frame.header.input_begin);
            try t.expectEqual(@as(u64, @intCast(schedule_index)), frame.header.schedule_begin);
            try t.expectEqual(input_counts[frame_index], frame.header.input_count);
            try t.expectEqual(schedule_counts[frame_index], frame.header.schedule_count);
            var rows = frame.records();
            for (0..input_counts[frame_index]) |_| {
                const row = (try rows.next()).?;
                try t.expect(row == .input);
                try t.expectEqualDeep(expected.inputs[input_index], row.input);
                input_index += 1;
            }
            for (0..schedule_counts[frame_index]) |_| {
                const row = (try rows.next()).?;
                try t.expect(row == .schedule);
                try t.expectEqualDeep(expected.schedule[schedule_index], row.schedule);
                schedule_index += 1;
            }
            try t.expect(try rows.next() == null);
            frame_index += 1;
        }
    }
    const evidence = try validator.finishAtEof();
    try t.expectEqual(@as(usize, 5), frame_index);
    try t.expectEqual(expected.inputs.len, input_index);
    try t.expectEqual(expected.schedule.len, schedule_index);
    try t.expectEqual(@as(u64, 11), evidence.total_inputs);
    try t.expectEqual(@as(u64, 6), evidence.total_schedule);
}

test "chunk source packed mixed cursors keep cross frame groups and independently advanced channels" {
    const f = try Fixture.create(.stream_serial_v1);
    defer t.allocator.destroy(f);
    const expected = try packedFixture(f);
    var memory: Memory = .{ .bytes = f.slice() };
    // Large reads also leave later frames buffered while the current frame's
    // multi-record iterator is live; byte reads cover every split within rows.
    for ([_]usize{ 1, 31, 4096 }) |width| {
        memory.max_read = width;
        var pre: PackedBuffers = .{};
        const prepared = try reader.preflight(memory.source(), pre.scratch(), packedLimits());
        try t.expectEqual(@as(u64, 11), prepared.framing.total_inputs);
        try t.expectEqual(@as(u64, 6), prepared.framing.total_schedule);
        try t.expectEqual(@as(u64, 5), prepared.framing.total_frames);
        try t.expectEqual(@as(u64, 6), prepared.total_operations);
        try t.expectEqual(@as(u64, 2), prepared.total_visibility);
        try t.expectEqual(@as(usize, 4), prepared.required_group_records);
        // Begin: 1+2. Tick A/B: 4+2+1. Render B/C: 1+1+1.
        // Render C: 1+1. Tick C/D/terminal: 3+1+2+0. End: excluded.
        try t.expectEqual(@as(u64, 7), prepared.conservative_operation_burst_records);
        var input_scratch: PackedBuffers = .{};
        var schedule_scratch: PackedBuffers = .{};
        var visibility_scratch: PackedBuffers = .{};
        var groups_scratch: PackedBuffers = .{};
        var storage: [4]trace.Input = undefined;
        var inputs = try reader.InputCursor.init(&prepared, input_scratch.scratch());
        var schedule = try reader.ScheduleCursor.init(&prepared, schedule_scratch.scratch());
        var visibility = try reader.VisibilityCursor.init(&prepared, visibility_scratch.scratch());
        var groups = try reader.GroupCursor.init(&prepared, groups_scratch.scratch(), &storage);
        const gate1 = (try visibility.next()).?;
        try t.expectEqual(@as(u64, 8), gate1.ordinal);
        try t.expectEqualDeep(expected.inputs[8], gate1.value);
        try t.expectEqual(@as(u64, 0), groups.groups);
        const begin = (try groups.next()).?;
        try t.expectEqual(@as(u64, 0), begin.input_begin);
        try t.expectEqual(@as(usize, 1), begin.records.len);
        try t.expectEqualDeep(expected.inputs[0], begin.marker());
        // Schedule advances to EOF before main input passes its first tick.
        for (expected.schedule, 0..) |value, index| {
            const row = (try schedule.next()).?;
            try t.expectEqual(@as(u64, @intCast(index)), row.ordinal);
            try t.expectEqualDeep(value, row.value);
        }
        try schedule.requireExhausted();
        const tick = (try groups.next()).?;
        try t.expectEqual(@as(u64, 1), tick.input_begin);
        try t.expectEqual(@as(usize, 4), tick.records.len);
        try t.expectEqual(@as(usize, 3), tick.facts().len);
        for (tick.records, expected.inputs[1..5]) |actual, value| try t.expectEqualDeep(value, actual);
        const gate2 = (try visibility.next()).?;
        try t.expectEqual(@as(u64, 9), gate2.ordinal);
        try t.expectEqualDeep(expected.inputs[9], gate2.value);
        try visibility.requireExhausted();
        const group_starts = [_]usize{ 5, 6, 7, 10 };
        const group_ends = [_]usize{ 6, 7, 10, 11 };
        for (group_starts, group_ends) |start, end| {
            const group = (try groups.next()).?;
            try t.expectEqual(@as(u64, @intCast(start)), group.input_begin);
            try t.expectEqual(end - start, group.records.len);
            for (group.records, expected.inputs[start..end]) |actual, value| try t.expectEqualDeep(value, actual);
        }
        try groups.requireExhausted();
        for (expected.inputs, 0..) |value, index| {
            const row = (try inputs.next()).?;
            try t.expectEqual(@as(u64, @intCast(index)), row.ordinal);
            try t.expectEqualDeep(value, row.value);
        }
        try inputs.requireExhausted();
    }
}

test "chunk source inclusive boundary burst cap uses verified full frames without another scan" {
    const f = try Fixture.create(.stream_serial_v1);
    defer t.allocator.destroy(f);
    _ = try packedFixture(f);
    var memory: Memory = .{ .bytes = f.slice(), .max_read = 13 };
    var buffers: PackedBuffers = .{};
    const unrestricted = try reader.preflight(memory.source(), buffers.scratch(), packedLimits());
    var bounded = packedLimits();
    bounded.max_conservative_operation_burst_records = 7;
    const exact = try reader.preflight(memory.source(), buffers.scratch(), bounded);
    try t.expectEqual(@as(u64, 7), exact.conservative_operation_burst_records);
    try t.expectEqualDeep(unrestricted.preflight_work, exact.preflight_work);
    try t.expectEqual(@as(u64, 17), exact.preflight_work.record_visits);
    bounded.max_conservative_operation_burst_records = 6;
    try t.expectError(error.OperationBurstTooLarge, reader.preflight(memory.source(), buffers.scratch(), bounded));
    bounded.max_conservative_operation_burst_records = 0;
    try t.expectError(error.InvalidLimits, reader.preflight(memory.source(), buffers.scratch(), bounded));
}

test "chunk source same frame marker bound intentionally overcounts an ordered capture history" {
    const f = try Fixture.create(.stream_serial_v1);
    defer t.allocator.destroy(f);
    var inputs: [7]trace.Input = undefined;
    inputs[0] = packedStep(f, .begin, 0);
    inputs[1] = packedStep(f, .control_tick, 0);
    inputs[2] = f.input(.{ .request = .{ .request_id = 1, .producer = 1, .producer_order = 1, .context = 1, .payload = set_state } });
    inputs[3] = f.input(worker());
    inputs[4] = packedStep(f, .render, 16);
    inputs[5] = packedStep(f, .control_tick, 0);
    inputs[6] = packedStep(f, .render, 16);
    const schedule = [_]trace.ScheduleEntry{ scheduleValue(0), scheduleValue(1), scheduleValue(2), scheduleValue(3) };
    var payload: [4096]u8 = undefined;
    // One possible ordered producer history puts one schedule after each
    // non-begin group. Its actual combined bursts are 1,4,2,2,2. The exporter
    // loses that inter-channel order, serializing all inputs before schedules.
    // Preflight must count all FOUR schedules for EVERY marker in this frame,
    // even begin and the last render whose next marker is the terminal end.
    // Bounds are 5,7,5,5,5: the first tick's request and worker facts make it
    // the UNIQUE maximum, and the next marker closing that tick is in this
    // SAME frame. The last render's separate terminal boundary cannot mask a
    // bug that undercounts only groups closed by a same-frame marker.
    f.appendFrame(try f.encoder.encodeData(&f.header, &payload, &inputs, &schedule));
    try f.finish();
    var memory: Memory = .{ .bytes = f.slice() };
    var buffers: PackedBuffers = .{};
    for ([_]usize{ 1, 37, 4096 }) |width| {
        memory.max_read = width;
        const prepared = try reader.preflight(memory.source(), buffers.scratch(), packedLimits());
        try t.expectEqual(@as(usize, 3), prepared.required_group_records);
        try t.expectEqual(@as(u64, 7), prepared.conservative_operation_burst_records);
        var bounded = packedLimits();
        bounded.max_conservative_operation_burst_records = 7;
        _ = try reader.preflight(memory.source(), buffers.scratch(), bounded);
        bounded.max_conservative_operation_burst_records = 6;
        try t.expectError(error.OperationBurstTooLarge, reader.preflight(memory.source(), buffers.scratch(), bounded));
        bounded.max_conservative_operation_burst_records = 4;
        // Deliberate false rejection of a possible fitting physical history.
        // The format does not authorize recovering that history from row order.
        try t.expectError(error.OperationBurstTooLarge, reader.preflight(memory.source(), buffers.scratch(), bounded));
    }
}

fn scheduleBurstFixture(f: *Fixture, schedule_count: usize) !void {
    try f.step(.begin, 0);
    try f.step(.control_tick, 0);
    // Repeated valid canonical schedule values avoid imposing any new schedule
    // sort/dedup rules. Schedule-only intermediate frames belong to the span.
    for (0..schedule_count) |_| try f.schedule(0);
    try f.finish();
}

fn preflightThenMarkMutation(source: reader.ImmutableSource, scratch: reader.Scratch, bounded: reader.Limits, started: *bool) !reader.Prepared {
    const prepared = try reader.preflight(source, scratch, bounded);
    started.* = true;
    return prepared;
}

test "chunk source explicit 1016 combined cap rejects before caller mutation while default remains uncapped" {
    // This sentinel verifies caller ordering only, not runtime replay coverage.
    for ([_]usize{ 1015, 1016 }) |schedule_count| {
        const f = try Fixture.create(.stream_serial_v1);
        defer t.allocator.destroy(f);
        try scheduleBurstFixture(f, schedule_count);
        var memory: Memory = .{ .bytes = f.slice() };
        var buffers: Buffers = .{};
        const unrestricted = try reader.preflight(memory.source(), buffers.scratch(), limits());
        try t.expectEqual(@as(usize, 1), unrestricted.required_group_records);
        try t.expectEqual(@as(u64, @intCast(schedule_count + 1)), unrestricted.conservative_operation_burst_records);
        try t.expectEqual(@as(u64, @intCast(schedule_count + 3)), unrestricted.preflight_work.record_visits);
        var bounded = limits();
        bounded.max_conservative_operation_burst_records = 1016;
        var mutation_started = false;
        if (schedule_count == 1015) {
            const exact = try preflightThenMarkMutation(memory.source(), buffers.scratch(), bounded, &mutation_started);
            try t.expectEqual(@as(u64, 1016), exact.conservative_operation_burst_records);
            try t.expect(mutation_started);
        } else {
            try t.expectError(error.OperationBurstTooLarge, preflightThenMarkMutation(memory.source(), buffers.scratch(), bounded, &mutation_started));
            try t.expect(!mutation_started);
        }
        // Queue capacity never replaces the independent finite input, schedule,
        // frame, byte, callback or record-visit budgets for each complete pass.
        bounded = limits();
        bounded.container.max_total_schedule = @intCast(schedule_count - 1);
        try t.expectError(error.WorkLimit, reader.preflight(memory.source(), buffers.scratch(), bounded));
        bounded = limits();
        bounded.max_record_visits = @intCast(schedule_count + 2);
        try t.expectError(error.WorkLimit, reader.preflight(memory.source(), buffers.scratch(), bounded));
    }
}

test "chunk source burst metadata never bypasses profile 3 counters terminal or truncated frame validation" {
    const f = try Fixture.create(.stream_serial_v1);
    defer t.allocator.destroy(f);
    _ = try packedFixture(f);
    var memory: Memory = .{ .bytes = f.slice() };
    var buffers: PackedBuffers = .{};
    var bounded = packedLimits();
    bounded.max_conservative_operation_burst_records = 1016;
    for (0..f.len) |length| {
        memory.bytes = f.bytes[0..length];
        if (reader.preflight(memory.source(), buffers.scratch(), bounded)) |_| return error.AcceptedTruncation else |_| {}
    }
    memory.bytes = f.slice();
    const first = c.preamble_bytes;
    const saved = f.bytes[first..][0..c.frame_header_bytes].*;
    // All these failures are the existing Validator's header checks; preflight
    // may not trust these frontiers/counts and issue resource metadata first.
    std.mem.writeInt(u64, f.bytes[first + 68 ..][0..8], std.math.maxInt(u64), .little);
    try t.expectError(error.InvalidOrder, reader.preflight(memory.source(), buffers.scratch(), bounded));
    @memcpy(f.bytes[first..][0..c.frame_header_bytes], &saved);
    std.mem.writeInt(u32, f.bytes[first + 76 ..][0..4], std.math.maxInt(u32), .little);
    try t.expectError(error.InvalidLength, reader.preflight(memory.source(), buffers.scratch(), bounded));
    @memcpy(f.bytes[first..][0..c.frame_header_bytes], &saved);
    std.mem.writeInt(u32, f.bytes[f.terminal_offset + 76 ..][0..4], 1, .little);
    try t.expectError(error.InvalidTerminal, reader.preflight(memory.source(), buffers.scratch(), bounded));
    const direct = try Fixture.create(.stream_direct_state_serial_v1);
    defer t.allocator.destroy(direct);
    try direct.step(.begin, 0);
    try direct.finish();
    memory.bytes = direct.slice();
    try t.expectError(error.UnsupportedProfile, reader.preflight(memory.source(), buffers.scratch(), bounded));
}

fn contextPair(f: *Fixture, serial: u64, args: s.context_host.Args, outcome: s.context_host.Outcome) !void {
    // Separate transport frames intentionally split each synchronous pair.
    try f.fact(.{ .context_host_operation = .{ .call = .{ .operation_serial = serial, .context = 1, .render_call_sequence = f.call, .args = args } } });
    try f.fact(.{ .context_host_operation = .{ .result = .{ .operation_serial = serial, .outcome = outcome } } });
}
fn contextFixture(f: *Fixture) !void {
    try f.step(.begin, 0);
    // Host arguments are only structurally encoded; this invalid bank must be
    // rejected by the actual API during recompute, never by generic preflight.
    try contextPair(f, 1, .{ .start = .{ .bank = .{ .context = 2, .index = 99, .incarnation = 0, .asset_generation = 0 }, .state = 0 } }, .{ .failed = .wrong_context });
    try contextPair(f, 2, .poll_receipt, .{ .receipt = null });
    try contextPair(f, 3, .poll_phase_receipt, .{ .phase_receipt = null });
    try f.step(.render, 16);
    try f.finish();
}

test "context source explicit preflight groups host pairs and retains immutable independent scans" {
    const f = try Fixture.create(.stream_context_serial_v1);
    defer t.allocator.destroy(f);
    try contextFixture(f);
    var memory: Memory = .{ .bytes = f.slice(), .max_read = 1 };
    var pre: Buffers = .{};
    try t.expectError(error.UnsupportedProfile, reader.preflight(memory.source(), pre.scratch(), limits()));
    const prepared = try reader.preflightWithContextCalls(memory.source(), pre.scratch(), limits());
    try t.expectEqual(s.RuntimeProfile.stream_context_serial_v1, prepared.runtime_profile);
    try t.expectEqual(@as(u64, 9), prepared.framing.total_inputs);
    try t.expectEqual(@as(u64, 6), prepared.total_operations);
    try t.expectEqual(@as(u64, 16), prepared.rendered_frames);
    try t.expectEqual(@as(usize, 2), prepared.required_group_records);
    try t.expectEqual(@as(u64, 2), prepared.conservative_operation_burst_records);
    var grouped: Buffers = .{};
    var ordered: Buffers = .{};
    var visible: Buffers = .{};
    var operation: [2]trace.Input = undefined;
    var groups = try reader.GroupCursor.init(&prepared, grouped.scratch(), &operation);
    var schedule = try reader.ScheduleCursor.init(&prepared, ordered.scratch());
    var visibility = try reader.VisibilityCursor.init(&prepared, visible.scratch());
    try schedule.requireExhausted();
    try visibility.requireExhausted();
    _ = (try groups.next()).?;
    for (1..4) |serial| {
        const group = (try groups.next()).?;
        try t.expectEqual(@as(usize, 2), group.records.len);
        try t.expectEqual(@as(u64, serial), group.marker().payload.context_host_operation.call.operation_serial);
        try t.expectEqual(@as(u64, serial), group.facts()[0].payload.context_host_operation.result.operation_serial);
    }
    try t.expectEqual(s.RuntimeStepKind.render, (try groups.next()).?.marker().payload.runtime_step.kind);
    try t.expectEqual(s.RuntimeStepKind.end, (try groups.next()).?.marker().payload.runtime_step.kind);
    try groups.requireExhausted();
    var bounded = limits();
    bounded.max_operation_records = 1;
    try t.expectError(error.OperationTooLarge, reader.preflightWithContextCalls(memory.source(), pre.scratch(), bounded));
    bounded = limits();
    bounded.max_operations = 5;
    try t.expectError(error.WorkLimit, reader.preflightWithContextCalls(memory.source(), pre.scratch(), bounded));
    bounded = limits();
    bounded.max_rendered_frames = 15;
    try t.expectError(error.WorkLimit, reader.preflightWithContextCalls(memory.source(), pre.scratch(), bounded));
    for ([_]usize{ 0, c.preamble_bytes - 1, f.terminal_offset, f.len - 1 }) |length| {
        memory.bytes = f.bytes[0..length];
        if (reader.preflightWithContextCalls(memory.source(), pre.scratch(), limits())) |_| return error.AcceptedTruncation else |_| {}
    }
}

test "context source binds host call context and render clock and rejects old profiles" {
    for (0..2) |mutation| {
        const f = try Fixture.create(.stream_context_serial_v1);
        defer t.allocator.destroy(f);
        try f.step(.begin, 0);
        // These pairs are structurally valid container records. The public
        // source cursor must additionally bind them to the actual runtime clock
        // and session, before any owner attachment can occur.
        try f.fact(.{ .context_host_operation = .{ .call = .{ .operation_serial = 1, .context = if (mutation == 0) 2 else 1, .render_call_sequence = if (mutation == 1) 2 else 0, .args = .poll_receipt } } });
        try f.fact(.{ .context_host_operation = .{ .result = .{ .operation_serial = 1, .outcome = .{ .receipt = null } } } });
        try f.finish();
        var memory: Memory = .{ .bytes = f.slice() };
        var buffers: Buffers = .{};
        if (reader.preflightWithContextCalls(memory.source(), buffers.scratch(), limits())) |_| return error.AcceptedMalformedJournal else |_| {}
    }
    for ([_]s.RuntimeProfile{ .stream_serial_v1, .stream_direct_state_serial_v1, .stream_fill_state_serial_v1 }) |profile| {
        const f = try Fixture.create(profile);
        defer t.allocator.destroy(f);
        try f.step(.begin, 0);
        try f.finish();
        var memory: Memory = .{ .bytes = f.slice() };
        var buffers: Buffers = .{};
        try t.expectError(error.UnsupportedProfile, reader.preflightWithContextCalls(memory.source(), buffers.scratch(), limits()));
    }
}

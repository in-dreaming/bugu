const std = @import("std");
const trace = @import("sme-trace");
const s = trace.schema;
const c = trace.chunks;
const expect = std.testing.expect;
const expectError = std.testing.expectError;

fn header() trace.Header {
    return .{ .compiler_version = 1, .algorithm_version = 1, .bank_content_hash = @splat(0x11), .profile = 1, .seed = 7, .initial_state_hash = @splat(0x22), .sample_rate = 48000, .quantum_frames = 256, .bank_major = 1, .bank_minor = 0, .bank_build_id = 1, .generation = 1, .capacity_profile_hash = @splat(0x33) };
}
fn preamble(profile: s.RuntimeProfile) !c.Preamble {
    return c.Preamble.init(c.Identity.fromHeader(header()), profile, @splat(0x44));
}
fn limits() c.LocalLimits {
    return .{ .max_total_inputs = 10_000, .max_total_schedule = 10_000, .max_frames = 10_000, .max_total_bytes = 10_000_000, .max_frame_payload_bytes = 1024 };
}
fn step(order: u64, profile: s.RuntimeProfile, kind: s.RuntimeStepKind) s.Input {
    return .{ .position = .{ .accepted_control_frame = order, .control_tick = order, .input_order = 0 }, .payload = .{ .runtime_step = .{ .profile = profile, .kind = kind, .context = 1, .render_call_sequence = 0, .render_gate = 0, .next_command_sequence = 1, .next_request_id = 1 } } };
}
fn request(order: u64) s.Input {
    return .{ .position = .{ .accepted_control_frame = order, .control_tick = order, .input_order = 0 }, .payload = .{ .request = .{ .request_id = order + 1, .producer = 1, .producer_order = order, .context = 1, .payload = .pause } } };
}
fn schedule(order: u64) s.ScheduleEntry {
    // Deliberately decreasing observed frames. Retention order is NOT a new
    // schedule timestamp sort requirement.
    return .{ .event = .{ .kind = .published, .context = 1, .transport_epoch = 1, .asset_generation = 1, .sequence = order, .observed_render_frame = 10_000 - order } };
}
fn success(encoder: c.Encoder, end: s.Input) c.Terminal {
    return .{ .status = .complete, .total_inputs = encoder.input_total + 1, .total_schedule = encoder.schedule_total, .data_chunk_count = encoder.next_sequence, .final_control_tick = end.position.control_tick, .final_control_frame = end.position.accepted_control_frame, .final_render_call_sequence = end.payload.runtime_step.render_call_sequence, .attempted_input_frontier = encoder.input_total + 1, .attempted_schedule_frontier = encoder.schedule_total };
}
fn feedAll(v: *c.Validator, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const result = try v.feed(bytes[offset..]);
        try expect(result.consumed != 0);
        offset += result.consumed;
    }
}
fn feedFrame(v: *c.Validator, frame: c.EncodedFrame) !c.VerifiedFrame {
    const a = try v.feed(frame.header);
    try expect(a.consumed == frame.header.len and a.frame == null);
    const b = try v.feed(frame.payload);
    try expect(b.consumed == frame.payload.len);
    return b.frame.?;
}
fn expectRejected(bytes: []const u8) !void {
    var scratch: [1024]u8 = undefined;
    var v = try c.Validator.init(&scratch, limits());
    feedAll(&v, bytes) catch return;
    _ = v.finishAtEof() catch return;
    return error.TestExpectedError;
}
/// Establish the valid prefix separately and demand the intended error while
/// feeding exactly the target frame. No successor or EOF check can mask a
/// missing validation through a stale chain or merely missing terminal.
fn expectFrameError(expected_error: anyerror, bytes: []const u8, frame_start: usize, frame_end: usize) !void {
    var scratch: [1024]u8 = undefined;
    var v = try c.Validator.init(&scratch, limits());
    try feedAll(&v, bytes[0..frame_start]);
    const inputs_before = v.input_total;
    const schedule_before = v.schedule_total;
    const sequence_before = v.next_sequence;
    try expectError(expected_error, feedAll(&v, bytes[frame_start..frame_end]));
    try std.testing.expectEqual(inputs_before, v.input_total);
    try std.testing.expectEqual(schedule_before, v.schedule_total);
    try std.testing.expectEqual(sequence_before, v.next_sequence);
    try expectError(error.InvalidState, v.finishAtEof());
}
const Fixture = struct {
    bytes: [4096]u8 = undefined,
    len: usize = 0,
    first: usize = 0,
    second: usize = 0,
    terminal: usize = 0,
    fn append(self: *Fixture, bytes: []const u8) void {
        @memcpy(self.bytes[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }
    fn appendFrame(self: *Fixture, frame: c.EncodedFrame) usize {
        const offset = self.len;
        self.append(frame.header);
        self.append(frame.payload);
        return offset;
    }
};
fn fixture() !Fixture {
    const p = try preamble(.stream_serial_v1);
    var f: Fixture = .{};
    var prefix: [c.preamble_bytes]u8 = undefined;
    f.append(try c.encodePreamble(&prefix, p));
    var encoder = try c.Encoder.init(p);
    var h: [c.frame_header_bytes]u8 = undefined;
    var payload: [1024]u8 = undefined;
    f.first = f.appendFrame(try encoder.encodeData(&h, &payload, &.{step(0, .stream_serial_v1, .begin)}, &.{}));
    f.second = f.appendFrame(try encoder.encodeData(&h, &payload, &.{request(1)}, &.{schedule(0)}));
    const end = step(2, .stream_serial_v1, .end);
    f.terminal = f.appendFrame(try encoder.encodeTerminal(&h, &payload, success(encoder, end), end));
    return f;
}
fn hash(domain: []const u8, first: []const u8, second: []const u8) s.Hash {
    var sha = std.crypto.hash.sha2.Sha256.init(.{});
    sha.update(domain);
    sha.update(first);
    sha.update(second);
    var result: s.Hash = undefined;
    sha.final(&result);
    return result;
}
/// Re-sign a deliberately malformed frame, proving checks do not rely solely
/// on accidental bit corruption failing a hash.
fn rehashFrame(bytes: []u8, offset: usize) void {
    const payload_len = std.mem.readInt(u32, bytes[offset + 12 ..][0..4], .little);
    const payload = bytes[offset + c.frame_header_bytes ..][0..payload_len];
    const payload_hash = hash("SME/chunk-payload/v1\x00", payload, "");
    @memcpy(bytes[offset + 116 ..][0..32], &payload_hash);
    const frame_hash = hash("SME/chunk-frame/v1\x00", bytes[offset..][0..148], payload);
    @memcpy(bytes[offset + 148 ..][0..32], &frame_hash);
}

test "chunk wire sizes identity bytes and profile separation are fixed" {
    try std.testing.expectEqual(@as(usize, 180), trace.codec.maxSize(c.FrameHeader));
    try std.testing.expectEqual(@as(usize, 262), trace.codec.maxSize(c.Preamble));
    try std.testing.expectEqual(@as(usize, 76), trace.codec.maxSize(c.Terminal));
    var old = header();
    old.complete = false;
    try expectError(error.IncompleteTrace, old.validate());
    const p = try c.Preamble.init(c.Identity.fromHeader(old), .stream_serial_v1, @splat(9));
    var bytes: [c.preamble_bytes]u8 = undefined;
    const encoded = try c.encodePreamble(&bytes, p);
    try expect(!old.complete);
    try std.testing.expectEqualSlices(u8, "SMECHN01", encoded[0..8]);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 2, 0, 1, 0, 1, 0, 6, 1, 0, 0, 2, 0, 0, 0 }, encoded[8..24]);
    var legacy_bytes: [155]u8 = undefined;
    var writer: trace.codec.Encoder = .{ .bytes = &legacy_bytes };
    try writer.put(old);
    try std.testing.expectEqualSlices(u8, legacy_bytes[0..154], encoded[56..210]);
    try std.testing.expectEqualDeep(p, try c.decodePreamble(encoded));
    try expectError(error.UnsupportedProfile, preamble(.resident_serial_v1));
    try expectError(error.InvalidPreamble, c.Preamble.init(c.Identity.fromHeader(old), .stream_serial_v1, @splat(0)));
    const p3 = try preamble(.stream_direct_state_serial_v1);
    try expect(!std.mem.eql(u8, &p.recording_id, &p3.recording_id));
    bytes[228] = 1;
    try expectError(error.InvalidPreamble, c.decodePreamble(&bytes));
    bytes[228] = 0;
    bytes[24] ^= 1;
    try expectError(error.HashMismatch, c.decodePreamble(&bytes));
}

test "chunk long recording exceeds 4096 in both independent channels with fixed scratch" {
    const p = try preamble(.stream_direct_state_serial_v1);
    var prefix: [c.preamble_bytes]u8 = undefined;
    var encoder = try c.Encoder.init(p);
    var h: [c.frame_header_bytes]u8 = undefined;
    var payload: [1024]u8 = undefined;
    var scratch: [1024]u8 = undefined;
    var v = try c.Validator.init(&scratch, limits());
    try feedAll(&v, try c.encodePreamble(&prefix, p));
    for (0..4200) |index| {
        const input = if (index == 0) step(0, p.runtime_profile, .begin) else request(index);
        const input_frame = try encoder.encodeData(&h, &payload, &.{input}, &.{});
        var raw: [s.max_record_bytes]u8 = undefined;
        var row: trace.codec.Encoder = .{ .bytes = &raw };
        try row.put(input);
        try std.testing.expectEqualSlices(u8, raw[0..row.offset], input_frame.payload[4..]);
        const got_input = try feedFrame(&v, input_frame);
        try std.testing.expectEqual(@as(u64, index), got_input.header.input_begin);
        try std.testing.expectEqual(@as(u64, index), got_input.header.schedule_begin);
        var input_iter = got_input.records();
        try std.testing.expectEqualDeep(input, (try input_iter.next()).?.input);
        try expect(try input_iter.next() == null);
        const expected_schedule = schedule(index);
        const got_schedule = try feedFrame(&v, try encoder.encodeData(&h, &payload, &.{}, &.{expected_schedule}));
        try std.testing.expectEqual(@as(u64, index + 1), got_schedule.header.input_begin);
        try std.testing.expectEqual(@as(u64, index), got_schedule.header.schedule_begin);
        var schedule_iter = got_schedule.records();
        try std.testing.expectEqualDeep(expected_schedule, (try schedule_iter.next()).?.schedule);
        try expect(try schedule_iter.next() == null);
    }
    const end = step(4200, p.runtime_profile, .end);
    const terminal = try feedFrame(&v, try encoder.encodeTerminal(&h, &payload, success(encoder, end), end));
    try expect(terminal.terminal.?.status == .complete);
    const evidence = try v.finishAtEof();
    try std.testing.expectEqual(c.EvidenceTier.framing_and_record_checks_only, evidence.evidence_tier);
    try std.testing.expectEqual(@as(u64, 4201), evidence.total_inputs);
    try std.testing.expectEqual(@as(u64, 4200), evidence.total_schedule);
    try std.testing.expectEqual(@as(u64, 8401), evidence.total_frames);
    try expectError(error.InvalidState, v.feed(""));
    try expectError(error.InvalidState, encoder.encodeData(&h, &payload, &.{request(4201)}, &.{}));
}

test "chunk every file truncation boundary is incomplete and bytewise delivery works" {
    const f = try fixture();
    for (0..f.len) |length| try expectRejected(f.bytes[0..length]);
    var scratch: [1024]u8 = undefined;
    var v = try c.Validator.init(&scratch, limits());
    for (f.bytes[0..f.len]) |byte| try feedAll(&v, &.{byte});
    _ = try v.finishAtEof();
    var without_terminal = try c.Validator.init(&scratch, limits());
    try feedAll(&without_terminal, f.bytes[0..f.terminal]);
    try expectError(error.MissingTerminal, without_terminal.finishAtEof());
}

test "chunk altered data header payload hash missing reorder duplicate and stale chains fail" {
    const original = try fixture();
    // Check every single-byte corruption of this fixture, including identity,
    // both headers, every record, hash fields, and terminal.
    for (0..original.len) |offset| {
        var f = original;
        f.bytes[offset] ^= 1;
        try expectRejected(f.bytes[0..f.len]);
    }
    var f = original;
    @memcpy(f.bytes[f.first..][0 .. original.len - original.second], original.bytes[original.second..original.len]);
    try expectRejected(f.bytes[0 .. f.first + original.len - original.second]);
    f = original;
    // A valid second frame cannot begin a stream (missing first frame).
    @memcpy(f.bytes[f.first..][0 .. original.terminal - original.second], original.bytes[original.second..original.terminal]);
    try expectRejected(f.bytes[0 .. f.first + original.terminal - original.second]);
    // Duplicate first frame after it was already accepted.
    var scratch: [1024]u8 = undefined;
    var v = try c.Validator.init(&scratch, limits());
    try feedAll(&v, original.bytes[0..original.second]);
    try expectError(error.InvalidChain, v.feed(original.bytes[original.first..original.second]));
    try expectError(error.InvalidState, v.finishAtEof());
    // Rehashing a stale predecessor does not fix the chain.
    f = original;
    f.bytes[f.second + 84] ^= 1;
    rehashFrame(&f.bytes, f.second);
    try expectFrameError(error.InvalidChain, f.bytes[0..f.len], f.second, f.terminal);
    // Both independent starts matter, including empty-channel frames.
    f = original;
    std.mem.writeInt(u64, f.bytes[f.first + 68 ..][0..8], 1, .little);
    rehashFrame(&f.bytes, f.first);
    try expectFrameError(error.InvalidOrder, f.bytes[0..f.len], f.first, f.second);
}

test "chunk terminal never certifies failure cancellation missing end stale totals or trailing bytes" {
    const original = try fixture();
    inline for (.{ c.TerminalStatus.recorder_failed, c.TerminalStatus.cancelled }) |status| {
        const p = try preamble(.stream_serial_v1);
        var encoder = try c.Encoder.init(p);
        var h: [c.frame_header_bytes]u8 = undefined;
        var payload: [1024]u8 = undefined;
        var prefix: [c.preamble_bytes]u8 = undefined;
        var scratch: [1024]u8 = undefined;
        var v = try c.Validator.init(&scratch, limits());
        try feedAll(&v, try c.encodePreamble(&prefix, p));
        const t: c.Terminal = .{ .status = status, .reason = if (status == .cancelled) .cancelled_by_host else .capacity_exhausted, .total_inputs = 0, .total_schedule = 0, .data_chunk_count = 0, .final_control_tick = 0, .final_control_frame = 0, .final_render_call_sequence = 0, .attempted_input_frontier = 1, .attempted_schedule_frontier = 0 };
        const frame = try feedFrame(&v, try encoder.encodeTerminal(&h, &payload, t, null));
        try expect(frame.terminal.?.status == status);
        try expectError(error.RecorderIncomplete, v.finishAtEof());
    }
    // Rehash invalid terminal fields so semantic framing checks must reject.
    for ([_]usize{ 4, 12, 20, 28, 36, 44, 52, 60, 68, 69 }) |field_offset| {
        var f = original;
        f.bytes[f.terminal + c.frame_header_bytes + field_offset] ^= 1;
        rehashFrame(&f.bytes, f.terminal);
        try expectFrameError(error.InvalidTerminal, f.bytes[0..f.len], f.terminal, f.len);
    }
    var f = original;
    f.bytes[f.len] = 0;
    try expectRejected(f.bytes[0 .. f.len + 1]);
    var scratch: [1024]u8 = undefined;
    var v = try c.Validator.init(&scratch, limits());
    try feedAll(&v, original.bytes[0..original.len]);
    try expectError(error.TrailingBytes, v.feed(original.bytes[original.terminal..original.len]));
    try expectError(error.InvalidState, v.finishAtEof());
}

test "chunk record lengths empty frames and unknown encodings reject after valid hashes" {
    const original = try fixture();
    for ([_]u32{ 0, 513, std.math.maxInt(u32) }) |bad_length| {
        var f = original;
        std.mem.writeInt(u32, f.bytes[f.first + c.frame_header_bytes ..][0..4], bad_length, .little);
        rehashFrame(&f.bytes, f.first);
        try expectFrameError(error.InvalidLength, f.bytes[0..f.len], f.first, f.second);
    }
    var f = original;
    std.mem.writeInt(u32, f.bytes[f.first + 64 ..][0..4], 0, .little);
    rehashFrame(&f.bytes, f.first);
    try expectFrameError(error.InvalidLength, f.bytes[0..f.len], f.first, f.second);
    f = original;
    std.mem.writeInt(u32, f.bytes[f.first + 64 ..][0..4], std.math.maxInt(u32), .little);
    rehashFrame(&f.bytes, f.first);
    try expectFrameError(error.InvalidLength, f.bytes[0..f.len], f.first, f.second);
    f = original;
    // First canonical record has Position (24 bytes), then u16 input tag.
    std.mem.writeInt(u16, f.bytes[f.first + c.frame_header_bytes + 4 + 24 ..][0..2], 65535, .little);
    rehashFrame(&f.bytes, f.first);
    try expectFrameError(error.InvalidEnum, f.bytes[0..f.len], f.first, f.second);
    f = original;
    // Turn the first runtime begin into an early end, still hash valid.
    f.bytes[f.first + c.frame_header_bytes + 4 + 24 + 2 + 4] = 4;
    rehashFrame(&f.bytes, f.first);
    try expectFrameError(error.UnexpectedEnd, f.bytes[0..f.len], f.first, f.second);
}

test "chunk declared sizes and cumulative damaged-input work budgets stop before payload reads" {
    const original = try fixture();
    var scratch: [1024]u8 = undefined;
    var local = limits();
    local.max_total_bytes = c.preamble_bytes + c.frame_header_bytes;
    var v = try c.Validator.init(&scratch, local);
    try expectError(error.WorkLimit, feedAll(&v, original.bytes[0..original.len]));
    try std.testing.expectEqual(@as(u64, c.preamble_bytes + c.frame_header_bytes), v.total_bytes);
    try std.testing.expectEqual(@as(usize, 0), v.payload_used);
    local = limits();
    local.max_frames = 1; // Data may not consume the reserved terminal frame.
    v = try c.Validator.init(&scratch, local);
    try expectError(error.WorkLimit, feedAll(&v, original.bytes[0..original.len]));
    local = limits();
    local.max_total_inputs = 1;
    v = try c.Validator.init(&scratch, local);
    try expectError(error.WorkLimit, feedAll(&v, original.bytes[0..original.len]));
    local = limits();
    local.max_total_schedule = 0;
    v = try c.Validator.init(&scratch, local);
    try expectError(error.WorkLimit, feedAll(&v, original.bytes[0..original.len]));
    var f = original;
    std.mem.writeInt(u32, f.bytes[f.first + 12 ..][0..4], std.math.maxInt(u32), .little);
    v = try c.Validator.init(&scratch, limits());
    try expectError(error.InvalidLength, feedAll(&v, f.bytes[0..f.len]));
    try std.testing.expectEqual(@as(usize, 0), v.payload_used);
    local = limits();
    local.max_frame_payload_bytes = 1025;
    try expectError(error.InvalidLimits, c.Validator.init(&scratch, local));
}

test "chunk encoder reserves terminal counters and failed writes leave chain unchanged" {
    const p = try preamble(.stream_serial_v1);
    var encoder = try c.Encoder.init(p);
    var h: [c.frame_header_bytes]u8 = undefined;
    var payload: [1024]u8 = undefined;
    var tiny: [1]u8 = undefined;
    try expectError(error.BufferTooSmall, encoder.encodeData(&h, &tiny, &.{request(1)}, &.{}));
    try expect(encoder.next_sequence == 0 and encoder.input_total == 0);
    try std.testing.expectEqualSlices(u8, &p.recording_id, &encoder.previous_hash);
    try expectError(error.InvalidLength, encoder.encodeData(&h, &payload, &.{}, &.{}));
    try expectError(error.UnexpectedEnd, encoder.encodeData(&h, &payload, &.{step(0, p.runtime_profile, .end)}, &.{}));
    const end = step(0, p.runtime_profile, .end);
    try expectError(error.InvalidTerminal, encoder.encodeTerminal(&h, &payload, success(encoder, end), null));
    encoder.input_total = std.math.maxInt(u64) - 1;
    try expectError(error.CounterOverflow, encoder.encodeData(&h, &payload, &.{request(1)}, &.{}));
    encoder = try c.Encoder.init(p);
    encoder.next_sequence = std.math.maxInt(u64) - 1;
    try expectError(error.CounterOverflow, encoder.encodeData(&h, &payload, &.{request(1)}, &.{}));
    encoder = try c.Encoder.init(p);
    encoder.schedule_total = std.math.maxInt(u64);
    try expectError(error.CounterOverflow, encoder.encodeData(&h, &payload, &.{}, &.{schedule(0)}));
}

test "chunk ordering persists across input-only and schedule-only frame boundaries" {
    const p = try preamble(.stream_serial_v1);
    var encoder = try c.Encoder.init(p);
    var h: [c.frame_header_bytes]u8 = undefined;
    var payload: [1024]u8 = undefined;
    var prefix: [c.preamble_bytes]u8 = undefined;
    var scratch: [1024]u8 = undefined;
    var v = try c.Validator.init(&scratch, limits());
    try feedAll(&v, try c.encodePreamble(&prefix, p));
    _ = try feedFrame(&v, try encoder.encodeData(&h, &payload, &.{request(10)}, &.{}));
    _ = try feedFrame(&v, try encoder.encodeData(&h, &payload, &.{}, &.{schedule(0)}));
    try expectError(error.InvalidOrder, encoder.encodeData(&h, &payload, &.{request(9)}, &.{}));
    var admission = request(11);
    admission.payload = .{ .admission = .{ .batch_id = 1, .content_hash = @splat(1), .kind = .commands, .gate = 5, .frame = 8, .commit_horizon = 9, .gate_order = 1, .disposition = .admitted } };
    _ = try feedFrame(&v, try encoder.encodeData(&h, &payload, &.{admission}, &.{}));
    _ = try feedFrame(&v, try encoder.encodeData(&h, &payload, &.{}, &.{schedule(1)}));
    admission.position.control_tick = 12;
    admission.position.accepted_control_frame = 12;
    // Position strictly advances; this must fail specifically because the
    // gate_order duplicates the previous admission across the schedule frame.
    try expectError(error.InvalidOrder, encoder.encodeData(&h, &payload, &.{admission}, &.{}));
    admission.payload.admission.gate_order = 2;
    const valid_frame = try encoder.encodeData(&h, &payload, &.{admission}, &.{});
    var malformed: Fixture = .{};
    _ = malformed.appendFrame(valid_frame);
    admission.payload.admission.gate_order = 1;
    // Preserve the exact row width and every header/frontier/Position field.
    // Only duplicate gate_order, then recompute BOTH hashes on this frame.
    var row: trace.codec.Encoder = .{ .bytes = malformed.bytes[c.frame_header_bytes + 4 .. malformed.len] };
    try row.put(admission);
    try std.testing.expectEqual(valid_frame.payload.len - 4, row.offset);
    rehashFrame(&malformed.bytes, 0);
    const before_sequence = v.next_sequence;
    try expectError(error.InvalidOrder, v.feed(malformed.bytes[0..malformed.len]));
    try std.testing.expectEqual(before_sequence, v.next_sequence);
    try expectError(error.InvalidState, v.finishAtEof());
}

test "chunk parser overflow and poisoned-frame retries fail closed" {
    var f = try fixture();
    var scratch: [1024]u8 = undefined;
    var v = try c.Validator.init(&scratch, limits());
    try feedAll(&v, f.bytes[0..c.preamble_bytes]);
    // Seed a near-exhausted running frontier to reach checked-add branches
    // without allocating or reading an astronomical recording.
    v.input_total = std.math.maxInt(u64);
    std.mem.writeInt(u64, f.bytes[f.first + 56 ..][0..8], std.math.maxInt(u64), .little);
    try expectError(error.CounterOverflow, v.feed(f.bytes[f.first..f.second]));
    try expectError(error.InvalidState, v.feed(""));
    try expectError(error.InvalidState, v.finishAtEof());
    f = try fixture();
    v = try c.Validator.init(&scratch, limits());
    try feedAll(&v, f.bytes[0..c.preamble_bytes]);
    v.next_sequence = std.math.maxInt(u64);
    std.mem.writeInt(u64, f.bytes[f.first + 48 ..][0..8], std.math.maxInt(u64), .little);
    try expectError(error.CounterOverflow, v.feed(f.bytes[f.first..f.second]));
    // A correctly hashed frame with a wrong record length fails without
    // committing any records, and cannot be retried with a repaired payload.
    f = try fixture();
    std.mem.writeInt(u32, f.bytes[f.first + c.frame_header_bytes ..][0..4], 0, .little);
    rehashFrame(&f.bytes, f.first);
    v = try c.Validator.init(&scratch, limits());
    try expectError(error.InvalidLength, feedAll(&v, f.bytes[0..f.second]));
    try expect(v.input_total == 0 and v.schedule_total == 0 and v.next_sequence == 0);
    f = try fixture();
    try expectError(error.InvalidState, v.feed(f.bytes[f.first..f.second]));
}

test "chunk rehashed successful terminal requires an exact end record" {
    const original = try fixture();
    // Terminal record offset: 180-byte header, 76-byte prefix, u32 row length,
    // Position (24), Input tag (2), then RuntimeStep version/profile/kind.
    const runtime_offset = original.terminal + c.frame_header_bytes + c.terminal_prefix_bytes + 4 + 24 + 2;
    var f = original;
    std.mem.writeInt(u16, f.bytes[runtime_offset + 2 ..][0..2], 3, .little);
    rehashFrame(&f.bytes, f.terminal);
    try expectFrameError(error.UnexpectedEnd, f.bytes[0..f.len], f.terminal, f.len);
    f = original;
    f.bytes[runtime_offset + 4] = @intFromEnum(s.RuntimeStepKind.begin);
    rehashFrame(&f.bytes, f.terminal);
    try expectFrameError(error.UnexpectedEnd, f.bytes[0..f.len], f.terminal, f.len);
    f = original;
    std.mem.writeInt(u32, f.bytes[f.terminal + c.frame_header_bytes + c.terminal_prefix_bytes ..][0..4], 0, .little);
    rehashFrame(&f.bytes, f.terminal);
    try expectFrameError(error.InvalidLength, f.bytes[0..f.len], f.terminal, f.len);
    f = original;
    // Invalid bool must not be normalized by decoding.
    f.bytes[f.terminal + c.frame_header_bytes + 68] = 2;
    rehashFrame(&f.bytes, f.terminal);
    try expectFrameError(error.InvalidBoolean, f.bytes[0..f.len], f.terminal, f.len);
}

test "chunk sequence gaps reordered valid frames and local record cap reject" {
    const original = try fixture();
    var f: Fixture = .{};
    f.append(original.bytes[0..original.first]);
    f.append(original.bytes[original.second..original.terminal]);
    f.append(original.bytes[original.first..original.second]);
    f.append(original.bytes[original.terminal..original.len]);
    try expectRejected(f.bytes[0..f.len]);
    f = original;
    std.mem.writeInt(u64, f.bytes[f.second + 48 ..][0..8], 2, .little);
    rehashFrame(&f.bytes, f.second);
    try expectFrameError(error.InvalidOrder, f.bytes[0..f.len], f.second, f.terminal);
    var scratch: [1024]u8 = undefined;
    var local = limits();
    local.max_frame_records = 1;
    var v = try c.Validator.init(&scratch, local);
    try expectError(error.WorkLimit, feedAll(&v, original.bytes[0..original.len]));
    try std.testing.expectEqual(@as(u64, 1), v.input_total);
    try std.testing.expectEqual(@as(usize, 0), v.payload_used);
}

test "synthetic long chunk bytes compose with public grammar through fixed scratch" {
    // Synthetic begin/control_tick/end facts only. This exercises composition
    // of the container and grammar APIs, not a real Runtime or Opus replay.
    const Cursor = @import("music").PublicReplayV1.ChunkCursor;
    const Consumer = struct {
        validator: c.Validator,
        cursor: Cursor,
        split_index: usize = 0,
        decoded_inputs: u64 = 0,
        fn feedBytes(self: *@This(), bytes: []const u8) !void {
            var offset: usize = 0;
            while (offset < bytes.len) {
                const split_end = @min(bytes.len, offset + 1 + self.split_index % 31);
                self.split_index += 1;
                while (offset < split_end) {
                    const result = try self.validator.feed(bytes[offset..split_end]);
                    try expect(result.consumed != 0);
                    offset += result.consumed;
                    if (result.frame) |frame| {
                        var records = frame.records();
                        while (try records.next()) |record| {
                            switch (record) {
                                .input => |input| {
                                    try self.cursor.feed(&.{input});
                                    self.decoded_inputs += 1;
                                },
                                .schedule => return error.UnexpectedScheduleInSyntheticFixture,
                            }
                        }
                        // Every verified record is consumed before any next
                        // feed can overwrite the validator's borrowed scratch.
                        try std.testing.expectEqual(self.validator.input_total, self.decoded_inputs);
                        try std.testing.expectEqual(self.decoded_inputs, self.cursor.records);
                    }
                }
            }
        }
    };
    const ticks: u64 = 4200;
    const p = try preamble(.stream_serial_v1);
    var scratch: [1024]u8 = undefined;
    var consumer: Consumer = .{ .validator = try c.Validator.init(&scratch, limits()), .cursor = try Cursor.begin(ticks + 2) };
    var prefix: [c.preamble_bytes]u8 = undefined;
    try consumer.feedBytes(try c.encodePreamble(&prefix, p));
    var encoder = try c.Encoder.init(p);
    var h: [c.frame_header_bytes]u8 = undefined;
    var payload: [1024]u8 = undefined;
    var inputs: [7]s.Input = undefined;
    var transport: Fixture = .{};
    var produced: u64 = 0;
    var batch_index: usize = 0;
    while (produced < ticks + 1) {
        const count: usize = @intCast(@min(1 + batch_index % inputs.len, ticks + 1 - produced));
        for (inputs[0..count], 0..) |*input, index| {
            const ordinal = produced + index;
            input.* = step(if (ordinal == 0) 0 else ordinal - 1, p.runtime_profile, if (ordinal == 0) .begin else .control_tick);
            input.position.accepted_control_frame = 0;
            input.position.input_order = ordinal;
        }
        _ = transport.appendFrame(try encoder.encodeData(&h, &payload, inputs[0..count], &.{}));
        produced += count;
        batch_index += 1;
        // Carry several wire frames in one transport block. Byte fragments can
        // straddle frame headers, record lengths, record bodies and frame ends.
        if (batch_index % 3 == 0) {
            try consumer.feedBytes(transport.bytes[0..transport.len]);
            transport.len = 0;
        }
    }
    var end = step(ticks, p.runtime_profile, .end);
    end.position.accepted_control_frame = 0;
    end.position.input_order = ticks + 1;
    _ = transport.appendFrame(try encoder.encodeTerminal(&h, &payload, success(encoder, end), end));
    try consumer.feedBytes(transport.bytes[0..transport.len]);
    try expect(!consumer.cursor.finished);
    const framing = try consumer.validator.finishAtEof();
    try consumer.cursor.finish();
    try std.testing.expectEqual(@as(u64, ticks + 2), framing.total_inputs);
    try std.testing.expectEqual(framing.total_inputs, consumer.decoded_inputs);
    try std.testing.expectEqual(@as(u64, 0), framing.total_schedule);
    try std.testing.expectEqual(ticks, consumer.cursor.tick);
    try expect(consumer.cursor.finished and consumer.cursor.ended);
    try std.testing.expectEqual(c.EvidenceTier.framing_and_record_checks_only, framing.evidence_tier);
}

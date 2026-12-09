const std = @import("std");
const trace = @import("sme-trace");
const music = @import("music");
const s = trace.schema;
const h = s.context_host;
const c = trace.chunks;
const t = std.testing;

fn bank() h.BankRef {
    return .{ .context = 1, .index = 0, .incarnation = 2, .asset_generation = 3 };
}
fn ticket(id: u64) h.Ticket {
    return .{ .context = 1, .request_id = id, .bank = bank() };
}
fn call(serial: u64, args: h.Args) h.Record {
    return .{ .call = .{ .operation_serial = serial, .context = 1, .render_call_sequence = 0, .args = args } };
}
fn result(serial: u64, outcome: h.Outcome) h.Record {
    return .{ .result = .{ .operation_serial = serial, .outcome = outcome } };
}
fn input(order: u64, record: h.Record) s.Input {
    return .{ .position = .{ .control_tick = 0, .accepted_control_frame = 0, .input_order = order }, .payload = .{ .context_host_operation = record } };
}
fn header() trace.Header {
    return .{ .compiler_version = 1, .algorithm_version = 1, .bank_content_hash = @splat(0x11), .profile = 1, .seed = 7, .initial_state_hash = @splat(0x22), .sample_rate = 48000, .quantum_frames = 256, .bank_major = 1, .bank_minor = 0, .bank_build_id = 1, .generation = 1, .capacity_profile_hash = @splat(0x33) };
}
fn preamble(profile: s.RuntimeProfile) !c.Preamble {
    return c.Preamble.init(c.Identity.fromHeader(header()), profile, @splat(0x44));
}
fn roundTrip(comptime T: type, value: T) !void {
    var bytes: [s.max_record_bytes]u8 = undefined;
    var encoder: trace.codec.Encoder = .{ .bytes = &bytes };
    try encoder.put(value);
    var decoder: trace.codec.Decoder = .{ .bytes = bytes[0..encoder.offset] };
    try t.expect(std.meta.eql(value, try decoder.get(T)));
    try decoder.finish();
}

test "context host explicit profile and wire codes preserve legacy request bytes" {
    try t.expectEqual(@as(u16, 7), @intFromEnum(s.RuntimeProfile.stream_context_serial_v1));
    try t.expectEqual(@as(u16, 14), @intFromEnum(s.InputTag.context_host_operation));
    try t.expectEqual(@as(u8, 4), @intFromEnum(h.Kind.poll_phase_receipt));
    try t.expect(@sizeOf(s.Input) <= s.max_record_bytes);
    comptime {
        @setEvalBranchQuota(20_000);
        if (trace.codec.maxSize(s.Input) > s.max_record_bytes) @compileError("host input exceeds canonical record bound");
    }
    var bytes: [64]u8 = undefined;
    var encoder: trace.codec.Encoder = .{ .bytes = &bytes };
    try encoder.put(@as(s.RequestPayload, .{ .context_scalar = .{ .key = 0x0102030405060708, .value_q16 = -2 } }));
    try t.expectEqualSlices(u8, &.{ 5, 0, 8, 7, 6, 5, 4, 3, 2, 1, 0xfe, 0xff, 0xff, 0xff }, bytes[0..encoder.offset]);
    inline for (.{ s.RuntimeProfile.resident_serial_v1, s.RuntimeProfile.stream_serial_v1, s.RuntimeProfile.stream_direct_state_serial_v1, s.RuntimeProfile.stream_fill_state_serial_v1 }) |profile| {
        encoder.offset = 0;
        try encoder.put(profile);
        try t.expectEqualSlices(u8, &.{ @as(u8, @intCast(@intFromEnum(profile))), 0 }, bytes[0..encoder.offset]);
    }
}

test "context host round trips four typed values and all original scalar bits" {
    const values = [_]h.RequestPayload{
        .{ .context_boolean = .{ .key = 0, .value = true } },
        .{ .context_integer = .{ .key = 7, .value = std.math.minInt(i64) } },
        .{ .context_integer = .{ .key = 7, .value = std.math.maxInt(i64) } },
        .{ .context_id = .{ .key = 0, .value = 0 } },
        .{ .context_id = .{ .key = std.math.maxInt(u64), .value = std.math.maxInt(u64) } },
        .{ .set_state = .{ .state = 0, .priority = 255 } },
        .stop_emergency,
    };
    for (values) |value| {
        try roundTrip(h.RequestPayload, value);
        try t.expect(std.meta.eql(value, try h.RequestPayload.fromPublic(value.toPublic())));
        const row = input(1, call(1, .{ .submit = .{ .bank = .{ .context = 0, .index = 99, .incarnation = 0, .asset_generation = 0 }, .payload = value } }));
        try row.validate(); // Structurally valid, including intentionally invalid API arguments.
        try roundTrip(s.Input, row);
    }
    for ([_]u32{ 0, 0x80000000, 1, 0x3effffff, 0x3f000000, 0x3f000001, 0x47000000, 0xc7000000, 0x7f800000, 0xff800000, 0x7fc12345, 0x7f812345 }) |bits| {
        const value: h.RequestPayload = .{ .context_scalar = .{ .key = 0, .scalar_bits = bits } };
        try roundTrip(h.RequestPayload, value);
        try t.expectEqual(bits, @as(u32, @bitCast(value.toPublic().set_context.value.scalar)));
        try t.expect(std.meta.eql(value, try h.RequestPayload.fromPublic(value.toPublic())));
        try input(1, call(1, .{ .submit = .{ .bank = bank(), .payload = value } })).validate();
    }
    // Existing Q16 request normalization is deliberately separate and unchanged.
    try t.expectEqual(@as(i32, 32768), try s.scalar(@as(f32, @bitCast(@as(u32, 0x3f000001)))));
    try t.expectError(error.InvalidScalar, s.scalar(@as(f32, @bitCast(@as(u32, 0x47000000)))));
    try t.expectError(error.InvalidScalar, s.scalar(@as(f32, @bitCast(@as(u32, 0x7f800000)))));
}

test "context host exact synchronous errors remain distinct and unknown errors fail closed" {
    inline for (@typeInfo(h.SyncError).@"enum".fields) |field| {
        const value: h.SyncError = @enumFromInt(field.value);
        try t.expectEqual(value, try h.SyncError.fromError(value.toError()));
        try roundTrip(h.Record, result(1, .{ .failed = value }));
    }
    try t.expect(try h.SyncError.fromError(error.InvalidState) != try h.SyncError.fromError(error.InvalidMusicGraph));
    try t.expectError(error.UnknownSynchronousError, h.SyncError.fromError(error.InvalidScalar));
    try t.expectError(error.UnknownSynchronousError, h.SyncError.fromError(error.OutOfMemory));
}

fn phase() h.PhaseReceipt {
    return .{ .context = 1, .transport_epoch = 1, .plan_id = 2, .plan_epoch = 1, .phase_id = 3, .asset_generation = 3, .outcome = .executed, .effective_frame = 64 };
}
test "context host receipt wire preserves accepted rejected applied and actual phase outcomes" {
    var cancelled = phase();
    cancelled.outcome = .cancelled;
    const events = [_]h.ReceiptEvent{
        .{ .accepted = .{ .control_tick = 1, .render_frame = 0 } },
        .{ .rejected = .request_in_progress },
        .{ .control_applied = .{ .control_tick = 2, .render_frame = 64, .input_order = 7 } },
        .{ .executed = phase() },
        .{ .cancelled_before_entry = cancelled },
        .unchanged,
    };
    for (events) |event| {
        const receipt: h.Receipt = .{ .ticket = ticket(1), .event = event };
        try receipt.validate();
        try roundTrip(h.Record, result(1, .{ .receipt = receipt }));
        try t.expect(std.meta.eql(receipt, h.Receipt.fromPublic(receipt.toPublic())));
    }
    try roundTrip(h.Record, result(1, .{ .receipt = null }));
    try roundTrip(h.Record, result(1, .{ .phase_receipt = null }));
    try roundTrip(h.Record, result(1, .{ .phase_receipt = phase() }));
    try t.expect(std.meta.eql(phase(), h.PhaseReceipt.fromPublic(phase().toPublic())));
    inline for (@typeInfo(h.Failure).@"enum".fields) |field| {
        const failure: h.Failure = @enumFromInt(field.value);
        try t.expectEqual(failure, h.Failure.fromPublic(failure.toPublic()));
    }
}

test "context host bounded journal preserves sync rejection ticket progression and null polls" {
    var journal = try h.Journal.init(8);
    try journal.accept(call(1, .{ .start = .{ .bank = bank(), .state = 0 } }));
    try journal.accept(result(1, .{ .failed = .invalid_music_graph }));
    try journal.accept(call(2, .{ .submit = .{ .bank = bank(), .payload = .{ .context_boolean = .{ .key = 7, .value = true } } } }));
    try journal.accept(result(2, .{ .submitted = ticket(1) }));
    try journal.boundary();
    try journal.accept(call(3, .poll_receipt));
    try journal.accept(result(3, .{ .receipt = null }));
    try journal.accept(call(4, .poll_receipt));
    try journal.accept(result(4, .{ .receipt = .{ .ticket = ticket(1), .event = .{ .accepted = .{ .control_tick = 1, .render_frame = 0 } } } }));
    try journal.accept(call(5, .poll_receipt));
    try journal.accept(result(5, .{ .receipt = .{ .ticket = ticket(1), .event = .{ .rejected = .request_in_progress } } }));
    try journal.accept(call(6, .{ .start = .{ .bank = bank(), .state = 4 } }));
    try journal.accept(result(6, .{ .submitted = ticket(2) }));
    try journal.accept(call(7, .poll_phase_receipt));
    try journal.accept(result(7, .{ .phase_receipt = phase() }));
    try journal.accept(call(8, .poll_phase_receipt));
    try journal.accept(result(8, .{ .phase_receipt = null }));
    try journal.finish();
    try t.expectEqual(@as(u64, 3), journal.next_request_id);
    try t.expectError(error.WorkLimit, journal.accept(call(9, .poll_receipt)));
}

test "context host journal rejects missing duplicate reordered and malformed pairs" {
    const start = call(1, .{ .start = .{ .bank = bank(), .state = 4 } });
    const submitted = result(1, .{ .submitted = ticket(1) });
    var journal = try h.Journal.init(3);
    try t.expectError(error.InvalidOrder, journal.accept(submitted));
    journal = try h.Journal.init(3);
    try journal.accept(start);
    try t.expectError(error.IncompleteTrace, journal.finish());
    try t.expectError(error.InvalidState, journal.accept(submitted));
    journal = try h.Journal.init(3);
    try journal.accept(start);
    try t.expectError(error.InvalidOrder, journal.accept(start));
    journal = try h.Journal.init(3);
    try journal.accept(start);
    try t.expectError(error.InvalidOrder, journal.boundary());
    journal = try h.Journal.init(3);
    try journal.accept(start);
    try t.expectError(error.InvalidOrder, journal.accept(result(2, .{ .submitted = ticket(1) })));
    journal = try h.Journal.init(3);
    try journal.accept(start);
    try t.expectError(error.InvalidOrder, journal.accept(result(1, .{ .submitted = ticket(2) })));
    journal = try h.Journal.init(3);
    try journal.accept(start);
    try t.expectError(error.InvalidEvent, journal.accept(result(1, .{ .receipt = null })));
    journal = try h.Journal.init(3);
    try journal.accept(call(1, .poll_phase_receipt));
    try t.expectError(error.InvalidEvent, journal.accept(result(1, .{ .receipt = null })));
    journal = try h.Journal.init(3);
    try journal.accept(start);
    try journal.accept(submitted);
    try t.expectError(error.InvalidOrder, journal.accept(submitted));
    journal = try h.Journal.init(3);
    try journal.accept(start);
    try journal.accept(result(1, .{ .failed = .command_queue_full }));
    try t.expect(journal.incomplete);
    try t.expectError(error.IncompleteTrace, journal.finish());
    try t.expectError(error.InvalidCapacity, h.Journal.init(0));
    try t.expectError(error.InvalidCapacity, h.Journal.init(h.max_operations + 1));
}

test "context host canonical decoder rejects malformed versions enum booleans and truncation" {
    var bad = call(1, .poll_receipt);
    bad.call.version = 2;
    try t.expectError(error.UnknownVersion, bad.validate());
    bad = call(1, .poll_receipt);
    bad.call.operation_serial = 0;
    try t.expectError(error.InvalidEvent, bad.validate());
    bad = call(1, .poll_receipt);
    bad.call.render_call_sequence = 1;
    try t.expectError(error.InvalidEvent, bad.validate());
    var bytes: [s.max_record_bytes]u8 = undefined;
    var encoder: trace.codec.Encoder = .{ .bytes = &bytes };
    try encoder.put(call(1, .{ .submit = .{ .bank = bank(), .payload = .{ .context_boolean = .{ .key = 7, .value = true } } } }));
    var decoder: trace.codec.Decoder = .{ .bytes = bytes[0 .. encoder.offset - 1] };
    try t.expectError(error.Truncated, decoder.get(h.Record));
    bytes[encoder.offset - 1] = 2;
    decoder = .{ .bytes = bytes[0..encoder.offset] };
    try t.expectError(error.InvalidBoolean, decoder.get(h.Record));
    bytes[0] = 255;
    decoder = .{ .bytes = bytes[0..encoder.offset] };
    try t.expectError(error.InvalidEnum, decoder.get(h.Record));
}

test "context host new tags reject old profiles while complete paired new journals encode" {
    const rows = [_]s.Input{ input(1, call(1, .poll_receipt)), input(2, result(1, .{ .receipt = null })) };
    try t.expectError(error.UnknownVersion, trace.replay.validateSequence(&rows));
    var buffer: [2048]u8 = undefined;
    try t.expectError(error.UnknownVersion, trace.encode(s.Input, &buffer, header(), &rows));
    var frame_header: [c.frame_header_bytes]u8 = undefined;
    inline for (.{ s.RuntimeProfile.stream_serial_v1, s.RuntimeProfile.stream_direct_state_serial_v1, s.RuntimeProfile.stream_fill_state_serial_v1 }) |profile| {
        var encoder = try c.Encoder.init(try preamble(profile));
        try t.expectError(error.UnsupportedProfile, encoder.encodeData(&frame_header, &buffer, &rows, &.{}));
    }
    var encoder = try c.Encoder.init(try preamble(.stream_context_serial_v1));
    const begin = contextStep(0, .begin);
    _ = try encoder.encodeData(&frame_header, &buffer, &.{ begin, rows[0] }, &.{});
    _ = try encoder.encodeData(&frame_header, &buffer, rows[1..], &.{});
    const end = contextStep(3, .end);
    const terminal = try encoder.encodeTerminal(&frame_header, &buffer, completeFor(encoder, end), end);
    try t.expect(encoder.sealed);
    var decoder: trace.codec.Decoder = .{ .bytes = terminal.payload };
    const value = try decoder.get(c.Terminal);
    try t.expectEqual(c.TerminalStatus.complete, value.status);
    try t.expectEqual(@as(u64, 4), value.total_inputs);
    var legacy_cursor = try music.PublicReplayV1.ChunkCursor.begin(10);
    try t.expectError(error.UnsupportedOperation, legacy_cursor.feed(&.{begin}));
}

fn contextStep(order: u64, kind: s.RuntimeStepKind) s.Input {
    return .{ .position = .{ .control_tick = 0, .accepted_control_frame = 0, .input_order = order }, .payload = .{ .runtime_step = .{ .profile = .stream_context_serial_v1, .kind = kind, .context = 1, .render_call_sequence = 0, .render_gate = 0, .next_command_sequence = 1, .next_request_id = 1 } } };
}
fn completeFor(encoder: c.Encoder, end: s.Input) c.Terminal {
    return .{ .status = .complete, .total_inputs = encoder.input_total + 1, .total_schedule = encoder.schedule_total, .data_chunk_count = encoder.next_sequence, .final_control_tick = end.position.control_tick, .final_control_frame = end.position.accepted_control_frame, .final_render_call_sequence = end.payload.runtime_step.render_call_sequence, .attempted_input_frontier = encoder.input_total + 1, .attempted_schedule_frontier = encoder.schedule_total };
}

test "context host encoder refuses complete queue full and missing pair journals" {
    for ([_]bool{ false, true }) |queue_full| {
        var encoder = try c.Encoder.init(try preamble(.stream_context_serial_v1));
        var frame_header: [c.frame_header_bytes]u8 = undefined;
        var buffer: [2048]u8 = undefined;
        const begin = contextStep(0, .begin);
        const invocation = input(1, call(1, .{ .start = .{ .bank = bank(), .state = 4 } }));
        _ = try encoder.encodeData(&frame_header, &buffer, &.{ begin, invocation }, &.{});
        if (queue_full) {
            const observation = input(2, result(1, .{ .failed = .command_queue_full }));
            _ = try encoder.encodeData(&frame_header, &buffer, &.{observation}, &.{});
        }
        const end = contextStep(3, .end);
        const expected = if (queue_full) error.IncompleteTrace else error.InvalidOrder;
        try t.expectError(expected, encoder.encodeTerminal(&frame_header, &buffer, completeFor(encoder, end), end));
        try t.expect(!encoder.sealed);
        // Scratch encoding cannot repair a missing pair or erase overload.
        try t.expectError(expected, encoder.encodeTerminal(&frame_header, &buffer, completeFor(encoder, end), end));
    }
}

test "context host Storage permanently fails incomplete terminal journals and releases ownership" {
    const recording = trace.chunk_recording;
    const frontier: recording.Frontier = .{ .control_tick = 0, .control_frame = 0, .render_call_sequence = 0 };
    for ([_]bool{ false, true }) |queue_full| {
        const storage = try t.allocator.create(recording.Storage);
        defer t.allocator.destroy(storage);
        storage.* = .{};
        try storage.init(try preamble(.stream_context_serial_v1), 17, 3);
        const scratch = try t.allocator.create(recording.Scratch);
        defer t.allocator.destroy(scratch);
        var exporter = try recording.Exporter.init(storage, scratch);
        defer {
            exporter.abandonArtifact() catch {};
            storage.serviceFailure();
            exporter.discardRemaining() catch {};
            exporter.deinit() catch {};
            storage.deinit() catch {};
        }
        try t.expectEqual(recording.CaptureResult.retained, storage.appendInput(contextStep(0, .begin), frontier));
        try t.expectEqual(recording.CaptureResult.retained, storage.appendInput(input(1, call(1, .{ .start = .{ .bank = bank(), .state = 4 } })), frontier));
        if (queue_full) try t.expectEqual(recording.CaptureResult.retained, storage.appendInput(input(2, result(1, .{ .failed = .command_queue_full })), frontier));
        try t.expectEqual(recording.CaptureResult.failed, storage.finish(contextStep(3, .end)));
        const failed = storage.status();
        try t.expect(failed.incomplete and failed.producer_closed and !failed.successful_end_staged);
        try t.expectEqual(c.TerminalReason.runtime_closure_failed, failed.reason);
        try t.expectEqual(recording.CaptureResult.failed, storage.finish(contextStep(3, .end)));
        try exporter.discardRemaining();
        try exporter.deinit();
        try storage.deinit();
    }
}

const f = music.CausalRecordingV1.format;
fn causalHeader() f.Header {
    var value = std.mem.zeroes(f.Header);
    value.magic = "SMECAU01".*;
    value.version = 1;
    value.recording_profile = 5;
    value.session = .{ .incarnation = 11, .interval_id = 13 };
    value.limits = .{};
    value.identity = .{ .compiler_version = 1, .algorithm_version = 1, .bank_content_hash = @splat(1), .bank_profile = 19, .seed = 23, .initial_state_hash = @splat(2), .sample_rate = 48000, .quantum_frames = 256, .bank_major = 1, .bank_minor = 0, .bank_build_id = 29, .generation = 31, .capacity_profile_hash = @splat(3), .source_set_hash = @splat(4), .service_profile_hash = @splat(5), .context = 37 };
    value.bindings.frontier = .{ .incarnation = 41, .generation = 1, .owner_identity = 43, .interval_id = 13 };
    value.bindings.acceptance = .{ .incarnation = 47, .generation = 1, .owner_identity = 43, .interval_id = 13 };
    value.bindings.readiness = .{ .incarnation = 53, .generation = 1, .owner_identity = 43, .interval_id = 13 };
    value.bindings.render = .{ .incarnation = 59, .generation = 1, .owner_identity = 61, .interval_id = 13 };
    const r = &value.bindings.render_manifest;
    r.interval_id = 13;
    r.renderer_identity = 61;
    r.control_frontier = value.bindings.frontier;
    r.stream_acceptance = value.bindings.acceptance;
    r.music_handle_incarnation = 1;
    r.music_context = 37;
    r.sample_rate = 48000;
    r.channels = 2;
    r.asset_generation = 31;
    const q = &value.bindings.readiness_manifest;
    q.interval_id = 13;
    q.renderer_identity = 61;
    q.control_frontier = value.bindings.frontier;
    q.stream_acceptance = value.bindings.acceptance;
    q.render_incarnation = 59;
    q.render_generation = 1;
    q.music_handle_incarnation = 1;
    q.music_context = 37;
    q.asset_generation = 31;
    q.bank_hash = @splat(1);
    q.profile_hash = @splat(5);
    return value;
}

test "context host shared new tags reject causal rules one and two and causal profile seven" {
    inline for (.{ @as(u16, 1), @as(u16, 2) }) |rules| {
        var identity = causalHeader();
        identity.identity.rules_version = rules;
        inline for (.{ h.RecordTag.call, h.RecordTag.result }) |tag| {
            var cursor = try f.Cursor.init(identity);
            const key: f.OperationKey = .{ .role = .control, .ordinal = 1 };
            try cursor.accept(.{ .begin = .{ .key = key, .args = .{ .tick = 1 } } });
            const row = input(1, if (tag == .call) call(1, .poll_receipt) else result(1, .{ .receipt = null }));
            try t.expectError(error.UnsupportedOperation, cursor.accept(.{ .input = .{ .key = key, .value = row } }));
        }
        identity.recording_profile = 7;
        try t.expectError(error.UnknownVersion, identity.validate());
    }
}

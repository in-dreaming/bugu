//! Focused backend tests. Deliberately prepared without compiling/running while
//! the baseline checkout is frozen. Import after exposing trace.chunk_recording.
const std = @import("std");
const trace = @import("sme-trace");
const r = trace.chunk_recording;
const c = trace.chunks;
const s = trace.schema;
const expect = std.testing.expect;
const expectError = std.testing.expectError;
const equal = std.testing.expectEqual;

fn preamble() !c.Preamble {
    return c.Preamble.init(c.Identity.fromHeader(.{
        .compiler_version = 1,
        .algorithm_version = 1,
        .bank_content_hash = @splat(0x11),
        .profile = 1,
        .seed = 7,
        .initial_state_hash = @splat(0x22),
        .sample_rate = 48000,
        .quantum_frames = 256,
        .bank_major = 1,
        .bank_minor = 0,
        .bank_build_id = 1,
        .generation = 1,
        .capacity_profile_hash = @splat(0x33),
    }), .stream_serial_v1, @splat(0x44));
}
fn frontier(n: u64) r.Frontier {
    return .{ .control_tick = n, .control_frame = n, .render_call_sequence = 0 };
}
fn step(n: u64, kind: s.RuntimeStepKind) s.Input {
    return .{ .position = .{ .control_tick = n, .accepted_control_frame = n, .input_order = 0 }, .payload = .{ .runtime_step = .{
        .profile = .stream_serial_v1,
        .kind = kind,
        .context = 1,
        .render_call_sequence = 0,
        .render_gate = 0,
        .next_command_sequence = 1,
        .next_request_id = 1,
    } } };
}
fn input(n: u64) s.Input {
    return .{ .position = .{ .control_tick = n, .accepted_control_frame = n, .input_order = 0 }, .payload = .{ .acoustic = .{
        .context = 1,
        .parameter = 1,
        .value_q16 = @intCast(n),
        .source_version = 1,
    } } };
}
fn schedule(n: u64) s.ScheduleEntry {
    return .{ .event = .{ .kind = .published, .context = 1, .transport_epoch = 1, .asset_generation = 1, .sequence = n, .observed_render_frame = 100_000 - n } };
}
const Harness = struct {
    storage: *r.Storage,
    scratch: *r.Scratch,
    exporter: r.Exporter,
    fn init() !Harness {
        const storage = try std.testing.allocator.create(r.Storage);
        errdefer std.testing.allocator.destroy(storage);
        storage.* = .{};
        try storage.init(try preamble(), 17, 3);
        const scratch = try std.testing.allocator.create(r.Scratch);
        errdefer std.testing.allocator.destroy(scratch);
        return .{ .storage = storage, .scratch = scratch, .exporter = try r.Exporter.init(storage, scratch) };
    }
    fn deinit(self: *Harness) void {
        self.exporter.abandonArtifact() catch {};
        self.storage.serviceFailure();
        self.exporter.discardRemaining() catch {};
        self.exporter.deinit() catch {};
        self.storage.deinit() catch {};
        std.testing.allocator.destroy(self.scratch);
        std.testing.allocator.destroy(self.storage);
    }
};
fn validator(scratch: []u8) !c.Validator {
    return c.Validator.init(scratch, .{ .max_total_inputs = 100_000, .max_total_schedule = 100_000, .max_frames = 100_000, .max_total_bytes = 100_000_000 });
}
fn feed(v: *c.Validator, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const result = try v.feed(bytes[offset..]);
        try expect(result.consumed > 0);
        offset += result.consumed;
    }
}
fn acceptBatch(v: *c.Validator, batch: r.EncodedBatch) !void {
    try feed(v, batch.preamble);
    try feed(v, batch.header);
    try feed(v, batch.payload);
}
fn ackNext(h: *Harness) !r.Lease {
    const lease = (try h.exporter.poll()).?;
    _ = try h.exporter.encodeLease(lease);
    try h.exporter.ack(lease);
    return lease;
}

test "chunk backend saturates exactly four combined cells and reserves failed terminal" {
    var h = try Harness.init();
    defer h.deinit();
    const capacity = r.data_cell_count * r.records_per_cell;
    for (0..capacity) |i| {
        const result = if (i % 2 == 0) h.storage.appendInput(input(i), frontier(i)) else h.storage.appendSchedule(schedule(i), frontier(i));
        try equal(r.CaptureResult.retained, result);
    }
    try equal(r.CaptureResult.failed, h.storage.appendInput(input(capacity), frontier(capacity)));
    const failed = h.storage.status();
    try equal(c.TerminalReason.capacity_exhausted, failed.reason);
    try expect(failed.producer_closed and failed.incomplete and !failed.successful_end_staged);
    try equal(@as(u64, capacity / 2), failed.retained_inputs);
    try equal(@as(u64, capacity / 2), failed.retained_schedule);
    for (0..r.data_cell_count) |i| {
        const lease = (try h.exporter.poll()).?;
        try equal(r.Kind.data, lease.kind);
        try equal(@as(u64, i), lease.sequence);
        const batch = try h.exporter.encodeLease(lease);
        var d: trace.codec.Decoder = .{ .bytes = batch.header };
        const header = try d.get(c.FrameHeader);
        try equal(@as(u32, r.records_per_cell), header.input_count + header.schedule_count);
        try h.exporter.ack(lease);
    }
    const terminal_lease = (try h.exporter.poll()).?;
    try equal(r.Kind.terminal, terminal_lease.kind);
    try equal(@as(u64, 4), terminal_lease.sequence);
    const batch = try h.exporter.encodeLease(terminal_lease);
    var d: trace.codec.Decoder = .{ .bytes = batch.payload };
    const terminal = try d.get(c.Terminal);
    try d.finish(); // Failure has NO fabricated end record or payload suffix.
    try equal(c.TerminalStatus.recorder_failed, terminal.status);
    try equal(@as(u64, capacity / 2 + 1), terminal.attempted_input_frontier);
    try equal(@as(u64, capacity), terminal.final_control_frame);
    try h.exporter.ack(terminal_lease);
    try expect(try h.exporter.poll() == null);
    try expect(h.storage.status().incomplete);
}

test "chunk backend terminal cannot overtake held or queued data" {
    var h = try Harness.init();
    defer h.deinit();
    try equal(r.CaptureResult.retained, h.storage.appendInput(step(0, .begin), frontier(0)));
    _ = h.storage.flush();
    const held = (try h.exporter.poll()).?;
    _ = h.storage.appendInput(input(1), frontier(1));
    _ = h.storage.flush();
    try equal(r.CaptureResult.retained, h.storage.finish(step(2, .end)));
    try expectError(error.Busy, h.exporter.poll());
    try expectError(error.InUse, h.storage.deinit());
    try expectError(error.InUse, h.exporter.deinit());
    _ = try h.exporter.encodeLease(held);
    try h.exporter.ack(held);
    try equal(r.Kind.data, (try ackNext(&h)).kind);
    try equal(r.Kind.terminal, (try ackNext(&h)).kind);
    try expect(!h.storage.status().incomplete);
    try expectError(error.UnconfirmedWrites, h.exporter.completion());
    try h.exporter.deinit();
    try h.storage.deinit();
    try expectError(error.InvalidState, h.storage.init(try preamble(), 17, 4));
}

test "chunk backend exact lease identity rejects every stale field and double ack" {
    var h = try Harness.init();
    defer h.deinit();
    _ = h.storage.appendInput(input(1), frontier(1));
    _ = h.storage.flush();
    const lease = (try h.exporter.poll()).?;
    try expectError(error.LeaseNotEncoded, h.exporter.ack(lease));
    _ = try h.exporter.encodeLease(lease);
    inline for (.{ "storage_address", "storage_id", "incarnation", "storage_generation", "cell_index", "cell_generation", "sequence" }) |field| {
        var bad = lease;
        @field(bad, field) += 1;
        try expectError(error.StaleLease, h.exporter.ack(bad));
        try expectError(error.Busy, h.exporter.poll());
    }
    var bad = lease;
    bad.recording_id[0] ^= 1;
    try expectError(error.StaleLease, h.exporter.ack(bad));
    bad = lease;
    bad.kind = .terminal;
    try expectError(error.StaleLease, h.exporter.ack(bad));
    try h.exporter.ack(lease);
    try expectError(error.StaleLease, h.exporter.ack(lease));
    _ = h.storage.appendInput(input(2), frontier(2));
    _ = h.storage.flush();
    const second = (try h.exporter.poll()).?;
    _ = try h.exporter.encodeLease(second);
    try expectError(error.StaleLease, h.exporter.ack(lease));
    try h.exporter.ack(second);
}

test "chunk backend cell reuse changes generation and cannot revive old capability" {
    var h = try Harness.init();
    defer h.deinit();
    _ = h.storage.appendInput(input(1), frontier(1));
    _ = h.storage.flush();
    const old = try ackNext(&h);
    for (2..6) |i| {
        _ = h.storage.appendInput(input(i), frontier(i));
        _ = h.storage.flush();
        const current = (try h.exporter.poll()).?;
        _ = try h.exporter.encodeLease(current);
        if (i == 5) {
            try equal(old.cell_index, current.cell_index);
            try expect(current.cell_generation > old.cell_generation);
            try expectError(error.StaleLease, h.exporter.ack(old));
        }
        try h.exporter.ack(current);
    }
}

test "chunk backend copied pre-bound exporter cannot claim second ownership" {
    var h = try Harness.init();
    defer h.deinit();
    var copied = h.exporter;
    try expect(try h.exporter.poll() == null);
    try expectError(error.InvalidIdentity, copied.poll());
    try expectError(error.InUse, r.Exporter.init(h.storage, h.scratch));
}

test "chunk backend repeat encoding is stable and owned input values cannot mutate" {
    var h = try Harness.init();
    defer h.deinit();
    var original = input(1);
    _ = h.storage.appendInput(original, frontier(1));
    original.payload.acoustic.value_q16 = 999;
    _ = h.storage.flush();
    const lease = (try h.exporter.poll()).?;
    const first = try h.exporter.encodeLease(lease);
    const hash = first.chunk_hash;
    const sequence = h.exporter.encoder.next_sequence;
    const again = try h.exporter.encodeLease(lease);
    try equal(sequence, h.exporter.encoder.next_sequence);
    try std.testing.expectEqualSlices(u8, &hash, &again.chunk_hash);
    var decoder: trace.codec.Decoder = .{ .bytes = again.payload };
    const size = try decoder.get(u32);
    var row: trace.codec.Decoder = .{ .bytes = again.payload[4..][0..size] };
    const got = try row.get(s.Input);
    try std.testing.expectEqualDeep(input(1), got);
    try h.exporter.ack(lease);
}

const FixedSink = struct {
    bytes: [8192]u8 = undefined,
    length: usize = 0,
    calls: usize = 0,
    max_write: usize = 7,
    block_next: bool = false,
    fail_next: bool = false,
    uncertain_next: bool = false,
    uncertain_after_accept: bool = false,
    fatal_after_accept: bool = false,
    bad_count: bool = false,
    bad_offset: bool = false,
    fn write(ctx: *anyopaque, offset: u64, bytes: []const u8) r.WriteResult {
        const self: *FixedSink = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        if (offset != self.length) {
            self.bad_offset = true;
            return .uncertain;
        }
        if (self.block_next) {
            self.block_next = false;
            return .would_block;
        }
        if (self.fail_next) {
            self.fail_next = false;
            return .failed;
        }
        if (self.uncertain_next) {
            self.uncertain_next = false;
            return .uncertain;
        }
        if (self.bad_count) return .{ .written = bytes.len + 1 };
        const n = @min(bytes.len, self.max_write);
        if (n > self.bytes.len - self.length) return .failed;
        @memcpy(self.bytes[self.length..][0..n], bytes[0..n]);
        self.length += n;
        if (self.fatal_after_accept) return .failed;
        if (self.uncertain_after_accept) return .uncertain;
        return .{ .written = n };
    }
    fn sink(self: *FixedSink) r.Sink {
        return .{ .context = self, .writeAt = write };
    }
};

test "chunk backend WouldBlock and partial writes preserve one lease and exact offsets" {
    var h = try Harness.init();
    defer h.deinit();
    _ = h.storage.appendInput(step(0, .begin), frontier(0));
    _ = h.storage.flush();
    _ = h.storage.finish(step(1, .end));
    var sink: FixedSink = .{ .block_next = true };
    try equal(r.WriteProgress.would_block, try h.exporter.writeStep(sink.sink(), 19));
    const lease = h.exporter.active.?;
    const hash = h.exporter.encoded.?.chunk_hash;
    try equal(@as(usize, 0), h.exporter.write_offset);
    try equal(r.WriteProgress.progress, try h.exporter.writeStep(sink.sink(), 19));
    try expectError(error.PartialWrite, h.exporter.ack(lease));
    const offset = h.exporter.write_offset;
    sink.block_next = true;
    try equal(r.WriteProgress.would_block, try h.exporter.writeStep(sink.sink(), 19));
    try equal(offset, h.exporter.write_offset);
    try std.testing.expectEqualDeep(lease, h.exporter.active.?);
    try std.testing.expectEqualSlices(u8, &hash, &h.exporter.encoded.?.chunk_hash);
    var completed = false;
    for (0..8192) |_| {
        const result = try h.exporter.writeStep(sink.sink(), 19);
        if (result == .terminal_accepted) {
            completed = true;
            break;
        }
        try expect(result == .progress or result == .frame_accepted);
    }
    try expect(completed and !sink.bad_offset);
    var scratch: [c.max_payload_bytes]u8 = undefined;
    var v = try validator(&scratch);
    try feed(&v, sink.bytes[0..sink.length]);
    const evidence = try v.finishAtEof();
    try equal(@as(u64, 2), evidence.total_inputs);
    try expect(!h.storage.status().incomplete);
    const completion = try h.exporter.completion();
    try equal(@as(u64, sink.length), completion.total_bytes);
    try equal(@as(u64, 2), completion.total_inputs);
    try std.testing.expectEqualSlices(u8, &evidence.terminal_hash, &completion.terminal_hash);
    try equal(r.WriteProgress.idle, try h.exporter.writeStep(sink.sink(), 19));
}

test "chunk backend zero write is bounded WouldBlock and zero budget makes no sink call" {
    var h = try Harness.init();
    defer h.deinit();
    _ = h.storage.appendInput(input(1), frontier(1));
    _ = h.storage.flush();
    var sink: FixedSink = .{ .max_write = 0 };
    try expectError(error.InvalidLimits, h.exporter.writeStep(sink.sink(), 0));
    try equal(@as(usize, 0), sink.calls);
    try equal(r.WriteProgress.would_block, try h.exporter.writeStep(sink.sink(), 32));
    try equal(@as(usize, 1), sink.calls);
    try equal(@as(usize, 0), h.exporter.write_offset);
}

test "chunk backend fatal and ambiguous writes fail immediately and cannot retry artifact" {
    inline for (.{ "fail_next", "uncertain_next", "bad_count" }) |failure| {
        var h = try Harness.init();
        defer h.deinit();
        _ = h.storage.appendInput(input(1), frontier(1));
        _ = h.storage.flush();
        var sink: FixedSink = .{};
        @field(sink, failure) = true;
        try equal(r.WriteProgress.failed, try h.exporter.writeStep(sink.sink(), 32));
        const status = h.storage.status();
        try expect(status.export_failed and status.incomplete and status.state == .failed);
        try equal(c.TerminalReason.export_failed, status.reason);
        try expect(!status.producer_closed); // Control hasn't reconciled yet.
        const lease = h.exporter.active.?;
        try expectError(error.ExportFailed, h.exporter.ack(lease));
        try equal(r.WriteProgress.failed, try h.exporter.writeStep(sink.sink(), 32));
        try equal(@as(usize, 1), sink.calls);
        h.storage.serviceFailure();
        try expect(h.storage.status().producer_closed);
        try expectError(error.InUse, h.exporter.deinit());
        try h.exporter.abandonArtifact();
        try expectError(error.StaleLease, h.exporter.ack(lease));
        try h.exporter.discardRemaining();
        try expect(!h.storage.status().terminal_acknowledged);
        try h.exporter.deinit();
        try h.storage.deinit();
    }
}

test "chunk backend failure is sticky after capacity is freed and keeps first reason" {
    var h = try Harness.init();
    defer h.deinit();
    for (0..r.data_cell_count) |i| {
        _ = h.storage.appendInput(input(i), frontier(i));
        _ = h.storage.flush();
    }
    _ = h.storage.appendInput(input(4), frontier(4));
    _ = try ackNext(&h);
    try equal(r.CaptureResult.failed, h.storage.appendInput(input(5), frontier(5)));
    try equal(r.CaptureResult.failed, h.storage.finish(step(6, .end)));
    h.storage.fail(.runtime_closure_failed, frontier(100));
    try equal(c.TerminalReason.capacity_exhausted, h.storage.status().reason);
    try equal(@as(u64, 4), h.storage.status().retained_inputs);
}

test "chunk backend append rejects fake end and finish requires genuine end" {
    var a = try Harness.init();
    defer a.deinit();
    try equal(r.CaptureResult.failed, a.storage.appendInput(step(0, .end), frontier(0)));
    try expect(!a.storage.status().successful_end_staged);
    var b = try Harness.init();
    defer b.deinit();
    _ = b.storage.appendInput(step(0, .begin), frontier(0));
    try equal(r.CaptureResult.failed, b.storage.finish(input(1)));
    try equal(c.TerminalReason.runtime_closure_failed, b.storage.status().reason);
    try expect(!b.storage.status().successful_end_staged);
}

test "chunk backend rejects malformed or reordered input before retention" {
    var a = try Harness.init();
    defer a.deinit();
    _ = a.storage.appendInput(input(2), frontier(2));
    _ = a.storage.flush();
    try equal(r.CaptureResult.failed, a.storage.appendInput(input(1), frontier(3)));
    try equal(@as(u64, 1), a.storage.status().retained_inputs);
    var b = try Harness.init();
    defer b.deinit();
    var bad = input(1);
    bad.payload.acoustic.context = 0;
    try equal(r.CaptureResult.failed, b.storage.appendInput(bad, frontier(1)));
    try equal(@as(u64, 0), b.storage.status().retained_inputs);
    var other_profile = step(1, .begin);
    other_profile.payload.runtime_step.profile = .stream_direct_state_serial_v1;
    var d = try Harness.init();
    defer d.deinit();
    try equal(r.CaptureResult.failed, d.storage.appendInput(other_profile, frontier(1)));
}

test "chunk backend late exporter failure supersedes producer success without mutating lease" {
    var h = try Harness.init();
    defer h.deinit();
    _ = h.storage.appendInput(step(0, .begin), frontier(0));
    _ = h.storage.finish(step(1, .end));
    _ = try ackNext(&h);
    const terminal = (try h.exporter.poll()).?;
    const encoded = try h.exporter.encodeLease(terminal);
    var saved_header: [c.frame_header_bytes]u8 = undefined;
    var saved_payload: [c.terminal_prefix_bytes + 4 + s.max_record_bytes]u8 = undefined;
    try expect(encoded.header.len == saved_header.len and encoded.payload.len <= saved_payload.len);
    @memcpy(&saved_header, encoded.header);
    @memcpy(saved_payload[0..encoded.payload.len], encoded.payload);
    try expect(h.storage.status().successful_end_staged);
    var sink: FixedSink = .{ .fail_next = true };
    // Manual ack of the previous batch transferred byte responsibility. This
    // sink simulates the same stream's known current offset without its data.
    sink.length = @intCast(h.exporter.stream_offset);
    try equal(r.WriteProgress.failed, try h.exporter.writeStep(sink.sink(), 32));
    const failed = h.storage.status();
    try expect(failed.incomplete and !failed.successful_end_staged and !failed.terminal_acknowledged);
    try std.testing.expectEqualSlices(u8, &saved_header, encoded.header);
    try std.testing.expectEqualSlices(u8, saved_payload[0..encoded.payload.len], encoded.payload);
    try expectError(error.ExportFailed, h.exporter.encodeLease(terminal));
    try std.testing.expectEqualSlices(u8, &saved_header, encoded.header);
    try std.testing.expectEqualSlices(u8, saved_payload[0..encoded.payload.len], encoded.payload);
    try expectError(error.ExportFailed, h.exporter.ack(terminal));
    try std.testing.expectEqualSlices(u8, &saved_header, encoded.header);
    try std.testing.expectEqualSlices(u8, saved_payload[0..encoded.payload.len], encoded.payload);
    const sink_calls = sink.calls;
    try equal(r.WriteProgress.failed, try h.exporter.writeStep(sink.sink(), 32));
    try equal(sink_calls, sink.calls);
    try std.testing.expectEqualSlices(u8, &saved_header, encoded.header);
    try std.testing.expectEqualSlices(u8, saved_payload[0..encoded.payload.len], encoded.payload);
}

test "chunk backend failure before terminal encoding emits failure without synthetic end" {
    var h = try Harness.init();
    defer h.deinit();
    var scratch: [c.max_payload_bytes]u8 = undefined;
    var v = try validator(&scratch);
    _ = h.storage.appendInput(step(0, .begin), frontier(0));
    _ = h.storage.finish(step(1, .end));
    const data = (try h.exporter.poll()).?;
    try acceptBatch(&v, try h.exporter.encodeLease(data));
    try h.exporter.ack(data);
    h.storage.fail(.cancelled_by_host, frontier(1));
    const terminal = (try h.exporter.poll()).?;
    const batch = try h.exporter.encodeLease(terminal);
    try acceptBatch(&v, batch);
    try expectError(error.RecorderIncomplete, v.finishAtEof());
    try equal(c.TerminalStatus.complete, h.storage.terminal.value.status); // Immutable published cell.
    var d: trace.codec.Decoder = .{ .bytes = batch.payload };
    const failed = try d.get(c.Terminal);
    try d.finish();
    try equal(c.TerminalStatus.recorder_failed, failed.status);
    try equal(@as(u64, 1), failed.total_inputs);
    try equal(@as(u64, 1), h.storage.status().retained_inputs);
    try h.exporter.ack(terminal);
    try expect(h.storage.status().incomplete);
}

test "chunk backend late cancellation cannot acknowledge an already encoded success" {
    var h = try Harness.init();
    defer h.deinit();
    _ = h.storage.appendInput(step(0, .begin), frontier(0));
    _ = h.storage.finish(step(1, .end));
    _ = try ackNext(&h);
    const terminal = (try h.exporter.poll()).?;
    const batch = try h.exporter.encodeLease(terminal);
    var saved_header: [c.frame_header_bytes]u8 = undefined;
    var saved_payload: [c.terminal_prefix_bytes + 4 + s.max_record_bytes]u8 = undefined;
    try expect(batch.header.len == saved_header.len and batch.payload.len <= saved_payload.len);
    @memcpy(&saved_header, batch.header);
    @memcpy(saved_payload[0..batch.payload.len], batch.payload);
    h.storage.fail(.cancelled_by_host, frontier(1));
    try expectError(error.ExportFailed, h.exporter.ack(terminal));
    try std.testing.expectEqualSlices(u8, &saved_header, batch.header);
    try std.testing.expectEqualSlices(u8, saved_payload[0..batch.payload.len], batch.payload);
    try expectError(error.ExportFailed, h.exporter.encodeLease(terminal));
    try std.testing.expectEqualSlices(u8, &saved_header, batch.header);
    try std.testing.expectEqualSlices(u8, saved_payload[0..batch.payload.len], batch.payload);
    var sink: FixedSink = .{};
    try equal(r.WriteProgress.failed, try h.exporter.writeStep(sink.sink(), 32));
    try equal(@as(usize, 0), sink.calls);
    try std.testing.expectEqualSlices(u8, &saved_header, batch.header);
    try std.testing.expectEqualSlices(u8, saved_payload[0..batch.payload.len], batch.payload);
    try expect(h.storage.status().incomplete and !h.storage.status().terminal_acknowledged);
    try equal(c.TerminalReason.cancelled_by_host, h.storage.status().reason);
}

test "chunk backend physically complete fatal or uncertain final write cannot issue export completion" {
    inline for (.{ "uncertain_after_accept", "fatal_after_accept" }) |mode| {
        var h = try Harness.init();
        defer h.deinit();
        _ = h.storage.appendInput(step(0, .begin), frontier(0));
        _ = h.storage.finish(step(1, .end));
        var sink: FixedSink = .{ .max_write = 8192 };
        var data_accepted = false;
        for (0..4) |_| {
            const progress = try h.exporter.writeStep(sink.sink(), 8192);
            if (progress == .frame_accepted) {
                data_accepted = true;
                break;
            }
            try equal(r.WriteProgress.progress, progress);
        }
        try expect(data_accepted);
        const terminal = (try h.exporter.poll()).?;
        _ = try h.exporter.encodeLease(terminal);
        try expectError(error.InvalidState, h.exporter.completion());
        try equal(r.WriteProgress.progress, try h.exporter.writeStep(sink.sink(), 8192)); // Header accepted.
        try expectError(error.InvalidState, h.exporter.completion());
        @field(sink, mode) = true;
        try equal(r.WriteProgress.failed, try h.exporter.writeStep(sink.sink(), 8192)); // Final payload written, result unknown.
        // Raw bytes alone cannot encode the sink's uncertainty or revoke this footer.
        var scratch: [c.max_payload_bytes]u8 = undefined;
        var v = try validator(&scratch);
        try feed(&v, sink.bytes[0..sink.length]);
        _ = try v.finishAtEof();
        try expect(h.storage.status().incomplete and h.storage.status().export_failed);
        try expect(!h.storage.status().terminal_acknowledged);
        try expectError(error.ExportFailed, h.exporter.completion());
        try expectError(error.ExportFailed, h.exporter.ack(terminal));
        try h.exporter.abandonArtifact();
        h.storage.serviceFailure();
        try h.exporter.discardRemaining();
        try expectError(error.StaleLease, h.exporter.ack(terminal));
        try h.exporter.deinit();
        try h.storage.deinit();
    }
}

test "chunk backend abandonment releases bounded ownership and old ack cannot revive it" {
    var h = try Harness.init();
    defer h.deinit();
    _ = h.storage.appendInput(input(1), frontier(1));
    _ = h.storage.flush();
    const old = (try h.exporter.poll()).?;
    _ = try h.exporter.encodeLease(old);
    _ = h.storage.appendSchedule(schedule(2), frontier(2)); // Partial active cell.
    try h.exporter.abandonArtifact();
    try expectError(error.InvalidState, h.exporter.discardRemaining());
    h.storage.serviceFailure();
    try expectError(error.StaleLease, h.exporter.ack(old));
    try h.exporter.discardRemaining();
    try h.exporter.deinit();
    try h.storage.deinit();
    try expectError(error.InvalidState, r.Exporter.init(h.storage, h.scratch));
    try expectError(error.InvalidState, h.storage.init(try preamble(), 17, 3));
    var fresh = try Harness.init();
    defer fresh.deinit();
    _ = fresh.storage.appendInput(input(1), frontier(1));
    _ = fresh.storage.flush();
    const current = (try fresh.exporter.poll()).?;
    _ = try fresh.exporter.encodeLease(current);
    try equal(old.storage_id, current.storage_id);
    try equal(old.incarnation, current.incarnation);
    try expect(old.storage_generation != current.storage_generation);
    try expectError(error.StaleLease, fresh.exporter.ack(old));
    try fresh.exporter.ack(current);
}

test "chunk backend checked counter and generation exhaustion never wrap" {
    inline for (.{ "input", "schedule", "sequence", "cell_generation" }) |which| {
        var h = try Harness.init();
        defer h.deinit();
        if (comptime std.mem.eql(u8, which, "input")) {
            h.storage.input_total = std.math.maxInt(u64) - 1;
            h.storage.published_inputs.store(h.storage.input_total, .release);
        } else if (comptime std.mem.eql(u8, which, "schedule")) {
            h.storage.schedule_total = std.math.maxInt(u64);
            h.storage.published_schedule.store(h.storage.schedule_total, .release);
        } else if (comptime std.mem.eql(u8, which, "sequence")) {
            h.storage.next_sequence = std.math.maxInt(u64) - 1;
            h.exporter.next_sequence = h.storage.next_sequence;
        } else h.storage.cells[0].generation = std.math.maxInt(u64);
        const result = if (comptime std.mem.eql(u8, which, "schedule")) h.storage.appendSchedule(schedule(1), frontier(1)) else h.storage.appendInput(input(1), frontier(1));
        try equal(r.CaptureResult.failed, result);
        try equal(c.TerminalReason.counter_exhausted, h.storage.status().reason);
        try expect(h.storage.terminal.value.counters_exhausted);
        try expect(h.storage.terminal.end == null);
    }
}

test "chunk backend sink absolute offset overflow fails before I/O" {
    var h = try Harness.init();
    defer h.deinit();
    _ = h.storage.appendInput(input(1), frontier(1));
    _ = h.storage.flush();
    h.exporter.stream_offset = std.math.maxInt(u64) - 1;
    var sink: FixedSink = .{};
    try expectError(error.CounterOverflow, h.exporter.writeStep(sink.sink(), 32));
    try equal(@as(usize, 0), sink.calls);
    try expect(h.storage.status().incomplete and h.storage.status().export_failed);
}

test "chunk backend more than 4096 mixed records uses unchanged fixed storage" {
    var h = try Harness.init();
    defer h.deinit();
    const usage = r.ramUsage();
    try equal(@sizeOf(r.Storage), usage.storage_bytes);
    try equal(@sizeOf(r.Scratch), usage.scratch_bytes);
    try equal(@sizeOf(r.Storage) + @sizeOf(r.Scratch) + @sizeOf(r.Exporter), usage.total_owned_bytes);
    var scratch: [c.max_payload_bytes]u8 = undefined;
    var v = try validator(&scratch);
    for (0..5000) |i| {
        try equal(r.CaptureResult.retained, h.storage.appendInput(if (i == 0) step(0, .begin) else input(i), frontier(i)));
        try equal(r.CaptureResult.retained, h.storage.appendSchedule(schedule(i), frontier(i)));
        if (i % 100 == 99) {
            _ = h.storage.flush();
            while (try h.exporter.poll()) |lease| {
                try acceptBatch(&v, try h.exporter.encodeLease(lease));
                try h.exporter.ack(lease);
            }
        }
    }
    try equal(r.CaptureResult.retained, h.storage.finish(step(5000, .end)));
    while (try h.exporter.poll()) |lease| {
        try acceptBatch(&v, try h.exporter.encodeLease(lease));
        try h.exporter.ack(lease);
    }
    const evidence = try v.finishAtEof();
    try equal(@as(u64, 5001), evidence.total_inputs);
    try equal(@as(u64, 5000), evidence.total_schedule);
    try std.testing.expectEqualDeep(usage, r.ramUsage());
}

test "chunk backend two-role publication keeps leased bytes immutable during producer failure" {
    var h = try Harness.init();
    defer h.deinit();
    _ = h.storage.appendInput(step(0, .begin), frontier(0));
    _ = h.storage.flush();
    const Roles = struct {
        storage: *r.Storage,
        exporter: *r.Exporter,
        lease_ready: std.Io.Event = .unset,
        producer_finished: std.Io.Event = .unset,
        result: ?anyerror = null, // Read only after join.

        fn run(self: *@This()) void {
            self.exercise() catch |err| {
                self.result = err;
                self.lease_ready.set(std.testing.io); // Do not strand Control on a worker error.
            };
        }
        fn exercise(self: *@This()) !void {
            const held = (try self.exporter.poll()).?;
            try equal(r.Kind.data, held.kind);
            const batch = try self.exporter.encodeLease(held);
            const saved_hash = batch.chunk_hash;
            var saved_payload: [s.max_record_bytes + 4]u8 = undefined;
            try expect(batch.payload.len <= saved_payload.len);
            @memcpy(saved_payload[0..batch.payload.len], batch.payload);
            self.lease_ready.set(std.testing.io);

            // Fixed work only. These samples can overlap real Control writes;
            // no timing-dependent value or inter-field snapshot is asserted.
            for (0..4096) |_| {
                const snapshot = self.storage.status();
                try expect(snapshot.incomplete);
                try expect(snapshot.retained_inputs <= 4 and snapshot.retained_schedule <= 3);
                try expect(snapshot.reason == .none or snapshot.reason == .capacity_exhausted);
            }
            // Timeout is solely a deadlock guard, never a scheduling oracle.
            try self.producer_finished.waitTimeout(std.testing.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
            const failed = self.storage.status();
            try expect(failed.producer_closed and failed.incomplete);
            try equal(c.TerminalReason.capacity_exhausted, failed.reason);
            const same = try self.exporter.encodeLease(held);
            try std.testing.expectEqualSlices(u8, &saved_hash, &same.chunk_hash);
            try std.testing.expectEqualSlices(u8, saved_payload[0..batch.payload.len], same.payload);
            try self.exporter.ack(held);
            try expectError(error.StaleLease, self.exporter.ack(held));

            // Exactly three later data cells, then reserved failed terminal.
            for (1..5) |sequence| {
                const current = (try self.exporter.poll()).?;
                try equal(@as(u64, sequence), current.sequence);
                try equal(if (sequence == 4) r.Kind.terminal else r.Kind.data, current.kind);
                _ = try self.exporter.encodeLease(current);
                try expectError(error.StaleLease, self.exporter.ack(held));
                try self.exporter.ack(current);
            }
            try expect(try self.exporter.poll() == null);
            try expectError(error.ExportFailed, self.exporter.completion());
        }
    };
    var roles: Roles = .{ .storage = h.storage, .exporter = &h.exporter };
    // Thread startup and join are host-only test scaffolding, never capture.
    const thread = try std.Thread.spawn(.{}, Roles.run, .{&roles});
    var joined = false;
    defer {
        if (!joined) {
            roles.producer_finished.set(std.testing.io);
            thread.join();
        }
    }
    try roles.lease_ready.waitTimeout(std.testing.io, .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } });
    for (1..4) |i| {
        try equal(r.CaptureResult.retained, h.storage.appendInput(input(i), frontier(i)));
        try equal(r.CaptureResult.retained, h.storage.appendSchedule(schedule(i), frontier(i)));
        try equal(r.CaptureResult.retained, h.storage.flush());
    }
    try equal(r.CaptureResult.failed, h.storage.appendInput(input(4), frontier(4)));
    roles.producer_finished.set(std.testing.io);
    thread.join();
    joined = true;
    if (roles.result) |err| return err;
    try h.exporter.deinit();
    try h.storage.deinit();
}

const std = @import("std");
const f = @import("music").CausalRecordingV1.format;
const t = std.testing;

pub fn header() f.Header {
    var h = std.mem.zeroes(f.Header);
    h.magic = "SMECAU01".*;
    h.version = 1;
    h.recording_profile = 5;
    h.session = .{ .incarnation = 11, .interval_id = 13 };
    h.limits = .{};
    h.identity = .{ .compiler_version = 1, .algorithm_version = 1, .bank_content_hash = @splat(1), .bank_profile = 19, .seed = 23, .initial_state_hash = @splat(2), .sample_rate = 48000, .quantum_frames = 256, .bank_major = 1, .bank_minor = 0, .bank_build_id = 29, .generation = 31, .capacity_profile_hash = @splat(3), .source_set_hash = @splat(4), .service_profile_hash = @splat(5), .context = 37 };
    h.bindings.frontier = .{ .incarnation = 41, .generation = 1, .owner_identity = 43, .interval_id = 13 };
    h.bindings.acceptance = .{ .incarnation = 47, .generation = 1, .owner_identity = 43, .interval_id = 13 };
    h.bindings.readiness = .{ .incarnation = 53, .generation = 1, .owner_identity = 43, .interval_id = 13 };
    h.bindings.render = .{ .incarnation = 59, .generation = 1, .owner_identity = 61, .interval_id = 13 };
    const r = &h.bindings.render_manifest;
    r.interval_id = 13;
    r.renderer_identity = 61;
    r.control_frontier = h.bindings.frontier;
    r.stream_acceptance = h.bindings.acceptance;
    r.music_handle_incarnation = 1;
    r.music_context = 37;
    r.sample_rate = 48000;
    r.channels = 2;
    r.asset_generation = 31;
    const q = &h.bindings.readiness_manifest;
    q.interval_id = 13;
    q.renderer_identity = 61;
    q.control_frontier = h.bindings.frontier;
    q.stream_acceptance = h.bindings.acceptance;
    q.render_incarnation = 59;
    q.render_generation = 1;
    q.music_handle_incarnation = 1;
    q.music_context = 37;
    q.asset_generation = 31;
    q.bank_hash = @splat(1);
    q.profile_hash = @splat(5);
    return h;
}
fn terminals(h: f.Header) [5]f.Record {
    var a = std.mem.zeroes(f.frontier.Terminal);
    a.incarnation = h.bindings.frontier.incarnation;
    a.generation = 1;
    a.owner_identity = 43;
    a.interval_id = 13;
    a.reason = .owner_boundary;
    var b = std.mem.zeroes(f.acceptance.Terminal);
    b.incarnation = h.bindings.acceptance.incarnation;
    b.generation = 1;
    b.owner_identity = 43;
    b.interval_id = 13;
    b.reason = .owner_boundary;
    var c = std.mem.zeroes(f.readiness.Terminal);
    c.incarnation = h.bindings.readiness.incarnation;
    c.generation = 1;
    c.manifest = h.bindings.readiness_manifest;
    var d = std.mem.zeroes(f.render.Terminal);
    d.incarnation = h.bindings.render.incarnation;
    d.generation = 1;
    d.manifest = h.bindings.render_manifest;
    d.reason = .host_quiescent;
    return .{ .{ .frontier_terminal = a }, .{ .acceptance_terminal = b }, .{ .readiness_terminal = c }, .{ .render_terminal = d }, .{ .group_event_queue_terminal = .{ .epoch = 1, .head = 0, .tail = 0 } } };
}
fn closurePayload(h: f.Header, output: []u8) ![]const u8 {
    var offset: usize = 0;
    for (terminals(h)) |record| offset += (try f.encodeRecord(record, output[offset..])).len;
    return output[0..offset];
}

test "causal header independently names version/profile and rejects old envelope" {
    const h = header();
    var buffer: [f.header_bytes]u8 = undefined;
    const bytes = try f.encodeHeader(h, &buffer);
    try t.expectEqualSlices(u8, "SMECAU01\x01\x00\x05\x00", bytes[0..12]);
    try t.expect(std.meta.eql(h, try f.decodeHeader(bytes)));
    buffer[7] = '2';
    try t.expectError(error.InvalidHeader, f.decodeHeader(&buffer));
    var bad = h;
    bad.recording_profile = 4;
    try t.expectError(error.UnknownVersion, bad.validate());
    bad = h;
    bad.identity.source_set_hash = @splat(0);
    try t.expectError(error.InvalidHeader, bad.validate());
    bad = h;
    bad.bindings.render_manifest.music_context += 1;
    try t.expectError(error.StaleIdentity, bad.validate());
}

test "causal poll record has independent hand-written golden bytes" {
    const record: f.Record = .{ .begin = .{ .key = .{ .role = .control, .ordinal = 1 }, .args = .poll_receipt } };
    const golden = [_]u8{ 20, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0 };
    var bytes: [64]u8 = undefined;
    try t.expectEqualSlices(u8, &golden, try f.encodeRecord(record, &bytes));
    try t.expect(std.meta.eql(record, try f.decodeRecord(&golden)));
    var bad = golden;
    bad[4] = 255;
    try t.expectError(error.InvalidEnum, f.decodeRecord(&bad));
    bad = golden;
    bad[0] = 21;
    try t.expectError(error.InvalidLength, f.decodeRecord(&bad));
    try t.expectError(error.InvalidLength, f.decodeRecord(golden[0..23]));
}

test "causal failed tick appends a stable result tag and retains executed identity" {
    const record: f.Record = .{ .end = .{ .key = .{ .role = .control, .ordinal = 1 }, .result = .{ .tick_failed = .{ .failure = .invalid_state, .control_tick = 3, .frontier_tick_serial = 5 } } } };
    const golden = [_]u8{
        40, 0, 0, 0, // payload length
        1, 0, 0, 0, // end
        0, 0, 0, 0, // Control
        1, 0, 0, 0, 0, 0, 0, 0, // operation ordinal
        8, 0, 0, 0, // appended tick_failed result tag
        2, 0, 0, 0, // stable FailureV1.invalid_state
        3, 0, 0, 0,
        0, 0, 0, 0,
        5, 0, 0, 0,
        0, 0, 0, 0,
    };
    var bytes: [64]u8 = undefined;
    try t.expectEqualSlices(u8, &golden, try f.encodeRecord(record, &bytes));
    try t.expect(std.meta.eql(record, try f.decodeRecord(&golden)));
    const begin: f.Record = .{ .begin = .{ .key = record.end.key, .args = .{ .tick = 0 } } };
    var cursor = try f.Cursor.init(header());
    try cursor.accept(begin);
    try cursor.accept(record);
    // Generic failures cannot discard the identity of an executed InvalidState.
    cursor = try f.Cursor.init(header());
    try cursor.accept(begin);
    try t.expectError(error.InvalidRecord, cursor.accept(.{ .end = .{ .key = record.end.key, .result = .{ .failed = .invalid_state } } }));
    inline for (.{ "control_tick", "frontier_tick_serial" }) |field| {
        var invalid = record;
        @field(invalid.end.result.tick_failed, field) = 0;
        cursor = try f.Cursor.init(header());
        try cursor.accept(begin);
        try t.expectError(error.InvalidRecord, cursor.accept(invalid));
    }
}

fn supplyRecord() f.Record {
    const h = header();
    var event: f.readiness.Event = .{
        .incarnation = h.bindings.readiness.incarnation,
        .generation = h.bindings.readiness.generation,
        .key = std.mem.zeroes(f.readiness.observation.QueryKey),
        .anchors = .{},
        .payload = .{ .tick_open = {} },
    };
    event.sequence = 1;
    event.key.interval_id = h.session.interval_id;
    event.payload = .{ .supply = .{
        .kind = .prefetch,
        .reached = f.readiness.observation.bit(.availability_sequence),
        .availability = .{ .attached = true, .requested_frame = 0, .sequence_before = 1, .error_code = @intFromError(error.InvalidState) },
        .error_code = @intFromError(error.InvalidState),
    } };
    return .{ .readiness = event };
}

test "causal normalization recognizes only exact availability failure prefixes" {
    const raw = supplyRecord();
    const normalized = try f.normalizeRecord(raw);
    var expected = raw;
    expected.readiness.payload.supply.error_code = f.observed_invalid_state;
    expected.readiness.payload.supply.availability.error_code = f.observed_invalid_state;
    try t.expect(std.meta.eql(expected, normalized));
    try t.expect(f.availabilityChanged(normalized.readiness.payload.supply));
    var cursor = try f.Cursor.init(header());
    try cursor.accept(normalized);
    var invalid = raw;
    invalid.readiness.payload.supply.cancel = true;
    try t.expectError(error.UnsupportedOperation, f.normalizeRecord(invalid));
    invalid = raw;
    invalid.readiness.payload.supply.availability.sequence_before = 0;
    try t.expectError(error.UnsupportedOperation, f.normalizeRecord(invalid));
    invalid = raw;
    invalid.readiness.payload.supply.error_code = @intFromError(error.OutOfMemory);
    try t.expectError(error.UnsupportedOperation, f.normalizeRecord(invalid));
    invalid = raw;
    invalid.readiness.payload = .{ .query_reads = .{ .error_code = @intFromError(error.InvalidState) } };
    try t.expectError(error.UnsupportedOperation, f.normalizeRecord(invalid));
    invalid.readiness.payload = .{ .query_reads = .{ .service_error = @intFromError(error.InvalidState) } };
    try t.expectError(error.UnsupportedOperation, f.normalizeRecord(invalid));
    invalid.readiness.payload = .{ .tick_close = @intFromError(error.OutOfMemory) };
    try t.expectError(error.UnsupportedOperation, f.normalizeRecord(invalid));
}

test "causal normalization preserves exact mismatched frame and final sequence reads" {
    var raw = supplyRecord();
    const supply = &raw.readiness.payload.supply;
    supply.availability.sequence_before = 2;
    supply.availability.frame = 32;
    supply.reached |= f.readiness.observation.bit(.availability_frame);
    try t.expect(f.availabilityChanged((try f.normalizeRecord(raw)).readiness.payload.supply));
    supply.availability.requested_frame = 32;
    supply.availability.consumed = 8;
    supply.availability.produced = 16;
    supply.availability.sequence_after = 4;
    supply.reached |= f.readiness.observation.bit(.availability_consumed) | f.readiness.observation.bit(.availability_produced) | f.readiness.observation.bit(.availability_after);
    const normalized = try f.normalizeRecord(raw);
    try t.expectEqual(supply.availability.sequence_after, normalized.readiness.payload.supply.availability.sequence_after);
    supply.availability.sequence_after = 2;
    // With equal sequences this is an unknown InvalidState, not a Render cut.
    try t.expectError(error.UnsupportedOperation, f.normalizeRecord(raw));
}

fn pinnedGroupReleaseRecord() f.Record {
    var raw = supplyRecord();
    raw.readiness.payload = .{ .reconciliation = .{
        .kind = .group_release,
        .handle = .{ .index = 0, .generation = 1 },
        .bank_generation = header().identity.generation,
        .pin_mask = 3,
        .error_code = @intFromError(error.DrainPending),
    } };
    return raw;
}

test "causal normalizes only the nonzero-pin group-release DrainPending prefix" {
    try t.expectEqual(@as(u32, 2), f.observed_drain_pending);
    for ([_]u16{ 1, 3 }) |pins| {
        var raw = pinnedGroupReleaseRecord();
        raw.readiness.payload.reconciliation.pin_mask = pins;
        const normalized = try f.normalizeRecord(raw);
        var expected = raw;
        expected.readiness.payload.reconciliation.error_code = 2;
        try t.expect(std.meta.eql(expected, normalized));
        try t.expect(f.groupReleasePinsPending(normalized.readiness.payload.reconciliation));
        var bytes: [f.max_record_bytes]u8 = undefined;
        const decoded = try f.decodeRecord(try f.encodeRecord(normalized, &bytes));
        try t.expect(std.meta.eql(expected, decoded));
        var cursor = try f.Cursor.init(header());
        try cursor.accept(decoded);
    }
}

test "causal group-release DrainPending rejects zero pins later reads and returns" {
    for (0..21) |mutation| {
        var raw = pinnedGroupReleaseRecord();
        const value = &raw.readiness.payload.reconciliation;
        switch (mutation) {
            0 => value.parent_attempt = 1,
            1 => value.handle.generation = 0,
            2 => value.bank_generation = 0,
            3 => value.pin_mask = null,
            4 => value.pin_mask = 0,
            5 => value.references = 0,
            6 => value.references_after = 0,
            7 => value.returned = true,
            8 => value.kind = .schedule_release,
            9 => value.error_code = @intFromError(error.InvalidState),
            10 => value.error_code = @intFromError(error.OutOfMemory),
            11 => value.validation_state = .free,
            12 => value.terminal_state = .free,
            13 => value.queue_refs = 0,
            14 => value.start_scheduled = false,
            15 => value.release_attempted = true,
            16 => value.instance.generation = 1,
            17 => value.states[0] = 1,
            18 => value.reservation = 1,
            19 => value.present = true,
            20 => value.block = .{ .index = 0, .generation = 1 },
            else => unreachable,
        }
        try t.expectError(error.UnsupportedOperation, f.normalizeRecord(raw));
        value.error_code = f.observed_drain_pending;
        // Unknown runtime error mutations become the supported code here;
        // every remaining shape mutation must still fail on file ingestion.
        if (mutation != 9 and mutation != 10) {
            var cursor = try f.Cursor.init(header());
            try t.expectError(error.UnsupportedOperation, cursor.accept(raw));
        }
    }
}

test "causal DrainPending classification rejects unparented close and other operations" {
    var raw = pinnedGroupReleaseRecord();
    raw.readiness.payload = .{ .stream_lifecycle = .{ .close = .{
        .handle = .{ .index = 1, .generation = 3 },
        .worker_busy = false,
        .validation = .{ .index_in_bounds = true, .occupied = true, .generation = 3 },
        .pending_job_reached = true,
        .pending_job = 0,
        .worker_idle_published = true,
        .error_code = @intFromError(error.DrainPending),
    } } };
    try t.expectError(error.UnsupportedOperation, f.normalizeRecord(raw));
    raw.readiness.payload.stream_lifecycle.close.error_code = f.observed_drain_pending;
    var cursor = try f.Cursor.init(header());
    try t.expectError(error.UnsupportedOperation, cursor.accept(raw));
    raw.readiness.payload = .{ .tick_close = @intFromError(error.DrainPending) };
    try t.expectError(error.UnsupportedOperation, f.normalizeRecord(raw));
    raw.readiness.payload = .{ .acquisition = .{ .kind = .collect_frame, .error_code = @intFromError(error.DrainPending) } };
    try t.expectError(error.UnsupportedOperation, f.normalizeRecord(raw));
}

fn pendingStreamCloseRecord() f.Record {
    var raw = supplyRecord();
    raw.readiness.payload = .{ .stream_lifecycle = .{ .close = .{
        .parent_attempt = 41,
        .handle = .{ .index = 1, .generation = 3 },
        .worker_busy = false,
        .validation = .{ .index_in_bounds = true, .occupied = true, .generation = 3 },
        .pending_job_reached = true,
        .pending_job = 0,
        .worker_idle_published = true,
        .error_code = @intFromError(error.DrainPending),
    } } };
    return raw;
}

test "causal pending-job close preserves the exact reached prefix and no return" {
    for ([_]u16{ 0, 1 }) |slot| {
        var raw = pendingStreamCloseRecord();
        raw.readiness.payload.stream_lifecycle.close.pending_job = slot;
        const normalized = try f.normalizeRecord(raw);
        var expected = raw;
        expected.readiness.payload.stream_lifecycle.close.error_code = f.observed_drain_pending;
        try t.expect(std.meta.eql(expected, normalized));
        try t.expect(f.streamClosePendingJob(normalized.readiness.payload.stream_lifecycle.close));
        var bytes: [f.max_record_bytes]u8 = undefined;
        const decoded = try f.decodeRecord(try f.encodeRecord(normalized, &bytes));
        try t.expect(std.meta.eql(expected, decoded));
        var cursor = try f.Cursor.init(header());
        try cursor.accept(decoded);
    }
}

test "causal pending-job close rejects busy absent stale later-read and return shapes" {
    for (0..22) |mutation| {
        var raw = pendingStreamCloseRecord();
        const value = &raw.readiness.payload.stream_lifecycle.close;
        switch (mutation) {
            0 => value.parent_attempt = 0,
            1 => value.handle.generation = 0,
            2 => value.worker_busy = null,
            3 => value.worker_busy = true,
            4 => value.validation.index_in_bounds = null,
            5 => value.validation.index_in_bounds = false,
            6 => value.validation.occupied = null,
            7 => value.validation.occupied = false,
            8 => value.validation.generation = null,
            9 => value.validation.generation = 4,
            10 => value.pending_job_reached = false,
            11 => value.pending_job = null,
            12 => value.visibility_refs = 0,
            13 => value.ring_references = 0,
            14 => value.guard = 0,
            15 => value.worker_idle_published = false,
            16 => value.stopped_published = true,
            17 => value.returned = true,
            18 => value.free_before = 0,
            19 => value.free_after = 1,
            20 => value.error_code = @intFromError(error.InvalidState),
            21 => value.error_code = @intFromError(error.OutOfMemory),
            else => unreachable,
        }
        try t.expectError(error.UnsupportedOperation, f.normalizeRecord(raw));
        if (mutation < 20) {
            value.error_code = f.observed_drain_pending;
            var cursor = try f.Cursor.init(header());
            try t.expectError(error.UnsupportedOperation, cursor.accept(raw));
        }
    }
    var raw = pendingStreamCloseRecord();
    // A failed cancel must not be mistaken for the nested close's failure.
    raw.readiness.payload = .{ .stream_lifecycle = .{ .cancel = .{
        .parent_attempt = 41,
        .handle = .{ .index = 1, .generation = 3 },
        .error_code = @intFromError(error.DrainPending),
    } } };
    try t.expectError(error.UnsupportedOperation, f.normalizeRecord(raw));
}

fn visibilityPendingStreamCloseRecord() f.Record {
    var raw = pendingStreamCloseRecord();
    const value = &raw.readiness.payload.stream_lifecycle.close;
    value.pending_job = null;
    value.visibility_refs = 1;
    return raw;
}

test "causal visibility-pending close preserves exact nonzero counts and reached prefix" {
    for ([_]u32{ 1, 3 }) |count| {
        var raw = visibilityPendingStreamCloseRecord();
        raw.readiness.payload.stream_lifecycle.close.visibility_refs = count;
        const normalized = try f.normalizeRecord(raw);
        var expected = raw;
        expected.readiness.payload.stream_lifecycle.close.error_code = f.observed_drain_pending;
        try t.expect(std.meta.eql(expected, normalized));
        try t.expect(f.streamCloseVisibilityPending(normalized.readiness.payload.stream_lifecycle.close));
        try t.expect(!f.streamClosePendingJob(normalized.readiness.payload.stream_lifecycle.close));
        var bytes: [f.max_record_bytes]u8 = undefined;
        const decoded = try f.decodeRecord(try f.encodeRecord(normalized, &bytes));
        try t.expect(std.meta.eql(expected, decoded));
        var cursor = try f.Cursor.init(header());
        try cursor.accept(decoded);
    }
}

test "causal visibility-pending close rejects absent zero busy pending stale and later reads" {
    for (0..25) |mutation| {
        var raw = visibilityPendingStreamCloseRecord();
        const value = &raw.readiness.payload.stream_lifecycle.close;
        switch (mutation) {
            0 => value.parent_attempt = 0,
            1 => value.handle.generation = 0,
            2 => value.worker_busy = null,
            3 => value.worker_busy = true,
            4 => value.validation.index_in_bounds = null,
            5 => value.validation.index_in_bounds = false,
            6 => value.validation.occupied = null,
            7 => value.validation.occupied = false,
            8 => value.validation.generation = null,
            9 => value.validation.generation = 4,
            10 => value.pending_job_reached = false,
            11 => value.pending_job = 0,
            12 => value.pending_job = 1,
            13 => value.visibility_refs = null,
            14 => value.visibility_refs = 0,
            15 => value.ring_references = 0,
            16 => value.guard = 0,
            17 => value.worker_idle_published = false,
            18 => value.stopped_published = true,
            19 => value.returned = true,
            20 => value.free_before = 0,
            21 => value.free_after = 1,
            22 => value.validation.generation = 0,
            23 => value.error_code = @intFromError(error.InvalidState),
            24 => value.error_code = @intFromError(error.OutOfMemory),
            else => unreachable,
        }
        try t.expectError(error.UnsupportedOperation, f.normalizeRecord(raw));
        if (mutation < 23) {
            value.error_code = f.observed_drain_pending;
            try t.expect(!f.streamCloseVisibilityPending(value.*));
            var cursor = try f.Cursor.init(header());
            try t.expectError(error.UnsupportedOperation, cursor.accept(raw));
        }
    }
    for ([_]u32{ 0, f.observed_invalid_state, std.math.maxInt(u32) }) |code| {
        var raw = visibilityPendingStreamCloseRecord();
        const value = &raw.readiness.payload.stream_lifecycle.close;
        value.error_code = code;
        try t.expect(!f.streamCloseVisibilityPending(value.*));
        if (code != 0) {
            var cursor = try f.Cursor.init(header());
            try t.expectError(error.UnsupportedOperation, cursor.accept(raw));
        }
    }
}

fn pendingGroupDesiredRecord() f.Record {
    var raw = supplyRecord();
    raw.readiness.payload = .{ .reconciliation = .{
        .kind = .group_desired,
        .parent_attempt = 31,
        .handle = .{ .index = 0, .generation = 1 },
        .instance = .{ .index = 0, .generation = 1 },
        .reservation = 1,
        .start_scheduled = true,
        .desired_active = true,
        .reservation_matches = true,
        .error_code = @intFromError(error.DrainPending),
    } };
    return raw;
}

test "causal group desired DrainPending preserves the actual matching-owner short circuit" {
    for ([_]u16{ 0, 1 }) |ordinal| {
        var raw = pendingGroupDesiredRecord();
        raw.readiness.payload.reconciliation.ordinal = ordinal;
        const normalized = try f.normalizeRecord(raw);
        var expected = raw;
        expected.readiness.payload.reconciliation.error_code = f.observed_drain_pending;
        try t.expect(std.meta.eql(expected, normalized));
        try t.expect(f.groupDesiredPending(normalized.readiness.payload.reconciliation));
        var bytes: [f.max_record_bytes]u8 = undefined;
        const decoded = try f.decodeRecord(try f.encodeRecord(normalized, &bytes));
        try t.expect(std.meta.eql(expected, decoded));
        var cursor = try f.Cursor.init(header());
        try cursor.accept(decoded);
    }
}

test "causal group desired DrainPending rejects missing short circuits extra reads and effects" {
    for (0..29) |mutation| {
        var raw = pendingGroupDesiredRecord();
        const value = &raw.readiness.payload.reconciliation;
        switch (mutation) {
            0 => value.kind = .group_release,
            1 => value.parent_attempt = 0,
            2 => value.handle.generation = 0,
            3 => value.instance.generation = 0,
            4 => value.reservation = 0,
            5 => value.start_scheduled = null,
            6 => value.start_scheduled = false,
            7 => value.desired_active = null,
            8 => value.desired_active = false,
            9 => value.reservation_matches = null,
            10 => value.reservation_matches = false,
            11 => value.instance_state = 0,
            12 => value.instance_current = false,
            13 => value.instance_matches = true,
            14 => value.release_attempted = true,
            15 => value.release_cas = 0,
            16 => value.returned = true,
            17 => value.pin_mask = 0,
            18 => value.references = 0,
            19 => value.references_after = 0,
            20 => value.bank_generation = 31,
            21 => value.block = .{ .index = 0, .generation = 1 },
            22 => value.start_order = 1,
            23 => value.desired_start_order = 1,
            24 => value.states[0] = 1,
            25 => value.present = true,
            26 => value.voice_count = 1,
            27 => value.error_code = @intFromError(error.InvalidState),
            28 => value.error_code = @intFromError(error.OutOfMemory),
            else => unreachable,
        }
        try t.expectError(error.UnsupportedOperation, f.normalizeRecord(raw));
        if (mutation < 27) {
            value.error_code = f.observed_drain_pending;
            var cursor = try f.Cursor.init(header());
            try t.expectError(error.UnsupportedOperation, cursor.accept(raw));
        }
    }
}

fn unavailableAcceptanceRecord() f.Record {
    const h = header();
    const selected: f.acceptance.observation.Selected = .{
        .slot = 0,
        .handle = .{ .index = 2, .generation = 7 },
        .descriptor = .{ .job = 11, .asset = 41, .generation = h.identity.generation, .transport_epoch = h.bindings.render_manifest.transport_epoch, .operation = .decode, .group = 0, .layer = 0, .loop_epoch = 0, .target_cursor = 0, .realize_frame = 0 },
        .ordinal = 0,
        .count = 16,
        .outcome = .ready,
        .failure_code = 0,
        .content_hash = @splat(1),
    };
    var value: f.acceptance.observation.Acceptance = .{
        .position = .{ .accepted_control_frame = 64, .control_tick = 1, .input_order = 0 },
        .batch_id = 1,
        .runtime_attached = true,
        .job_slots = 1,
        .scanned = 1,
        .selected = selected,
        .availability = .{ .attached = true, .requested_frame = 64, .sequence_before = 1, .error_code = @intFromError(error.InvalidState) },
        .outcome = .availability_unavailable,
        .error_code = @intFromError(error.InvalidState),
    };
    value.states[0] = .completed;
    value.completed[0] = .{ .job = selected.descriptor.job, .handle = selected.handle, .generation = selected.descriptor.generation, .transport_epoch = selected.descriptor.transport_epoch };
    return .{ .acceptance = .{
        .incarnation = h.bindings.acceptance.incarnation,
        .generation = h.bindings.acceptance.generation,
        .owner_identity = h.bindings.acceptance.owner_identity,
        .interval_id = h.session.interval_id,
        .sequence = 1,
        .kind = .acceptance,
        .phase = .accept,
        .tick_serial = 1,
        .control_tick = 1,
        .attempt_ordinal = 1,
        .position = value.position,
        .batch_id = value.batch_id,
        .acceptance = value,
    } };
}

test "causal acceptance normalization preserves each exact unavailable availability prefix" {
    for (0..3) |cause| {
        var raw = unavailableAcceptanceRecord();
        const availability = &raw.acceptance.acceptance.?.availability;
        if (cause != 0) {
            availability.sequence_before = 2;
            availability.frame = if (cause == 1) 96 else 64;
        }
        if (cause == 2) {
            availability.consumed = 8;
            availability.produced = 16;
            availability.sequence_after = 4;
        }
        const normalized = try f.normalizeRecord(raw);
        var expected = raw;
        expected.acceptance.acceptance.?.error_code = f.observed_invalid_state;
        expected.acceptance.acceptance.?.availability.error_code = f.observed_invalid_state;
        try t.expect(std.meta.eql(expected, normalized));
        try t.expect(f.acceptanceAvailabilityChanged(normalized.acceptance.acceptance.?));
        var cursor = try f.Cursor.init(header());
        try cursor.accept(normalized);
        var bytes: [f.max_record_bytes]u8 = undefined;
        const decoded = try f.decodeRecord(try f.encodeRecord(normalized, &bytes));
        try t.expect(std.meta.eql(normalized, decoded));
        cursor = try f.Cursor.init(header());
        try cursor.accept(decoded);
    }
}

test "causal acceptance unavailable rejects every later optional read and effect" {
    const Worker = @typeInfo(@FieldType(f.acceptance.observation.Acceptance, "actual_worker")).optional.child;
    const worker: Worker = .{
        .job = 11,
        .asset = 41,
        .generation = 31,
        .transport_epoch = 1,
        .operation = .decode,
        .state = .ready,
        .pcm_start = 0,
        .pcm_end = 16,
        .available_frames = 16,
        .channel_count = 2,
        .content_hash = @splat(1),
        .readiness_version = 1,
        .failure_code = 0,
        .group = 0,
        .layer = 0,
        .loop_epoch = 0,
        .target_cursor = 0,
        .realize_frame = 0,
        .job_descriptor_hash = @splat(1),
    };
    inline for (.{ "ring_capacity", "publication_preflight", "publication_commit", "last_batch_id", "next_snapshot", "cancel", "stopped", "generation", "transport_epoch", "stale", "actual_worker", "coordinate", "ring_produced", "ring_writable", "publication", "accepted" }) |field| {
        var raw = unavailableAcceptanceRecord();
        if (comptime std.mem.eql(u8, field, "actual_worker")) {
            raw.acceptance.acceptance.?.actual_worker = worker;
        } else if (comptime std.mem.eql(u8, field, "accepted")) {
            raw.acceptance.acceptance.?.accepted = .{ .input = .{ .position = raw.acceptance.position, .payload = .{ .worker = worker } }, .handle = raw.acceptance.acceptance.?.selected.?.handle, .stale = false };
        } else {
            const T = @typeInfo(@TypeOf(@field(raw.acceptance.acceptance.?, field))).optional.child;
            @field(raw.acceptance.acceptance.?, field) = std.mem.zeroes(T);
        }
        try t.expectError(error.UnsupportedOperation, f.normalizeRecord(raw));
    }
    inline for (std.meta.fields(f.acceptance.observation.Effects)) |field| {
        var raw = unavailableAcceptanceRecord();
        @field(raw.acceptance.acceptance.?.effects, field.name) = true;
        try t.expectError(error.UnsupportedOperation, f.normalizeRecord(raw));
    }
    var raw = unavailableAcceptanceRecord();
    raw.acceptance.acceptance.?.ring_publish.write = 0;
    try t.expectError(error.UnsupportedOperation, f.normalizeRecord(raw));
}

test "causal acceptance unavailable rejects malformed identity unknown errors and invented causes" {
    for (0..25) |mutation| {
        var raw = unavailableAcceptanceRecord();
        const value = &raw.acceptance.acceptance.?;
        switch (mutation) {
            0 => value.runtime_attached = false,
            1 => value.replay_mode = true,
            2 => value.representation_complete = false,
            3 => value.scanned = 0,
            4 => value.selected = null,
            5 => value.selected.?.slot = 1,
            6 => value.selected.?.count = 0,
            7 => value.states[0] = .free,
            8 => value.completed[0].job += 1,
            9 => value.completed[0].handle.generation += 1,
            10 => value.completed[0].generation += 1,
            11 => value.completed[0].transport_epoch += 1,
            12 => value.availability.requested_frame = null,
            13 => value.availability.requested_frame = 63,
            14 => value.availability.available = 0,
            15 => value.availability.sequence_before = 0,
            16 => value.availability.frame = 64,
            17 => value.error_code = @intFromError(error.DrainPending),
            18 => value.availability.error_code = @intFromError(error.OutOfMemory),
            19 => value.outcome = .accepted,
            20 => raw.acceptance.visibility = .{},
            21 => raw.acceptance.position.accepted_control_frame = 63,
            22 => raw.acceptance.batch_id = 2,
            23 => raw.acceptance.kind = .visibility_poll,
            24 => {
                value.availability.sequence_before = 2;
                value.availability.frame = 64;
                value.availability.consumed = 8;
                value.availability.produced = 16;
                value.availability.sequence_after = 2;
            },
            else => unreachable,
        }
        try t.expectError(error.UnsupportedOperation, f.normalizeRecord(raw));
    }
    var canonical = try f.normalizeRecord(unavailableAcceptanceRecord());
    canonical.acceptance.acceptance.?.effects.job_released = true;
    var cursor = try f.Cursor.init(header());
    try t.expectError(error.UnsupportedOperation, cursor.accept(canonical));
}

test "causal codec rejects noncanonical scalar tags without encoder assistance" {
    var d: f.Decoder = .{ .bytes = &.{2} };
    try t.expectError(error.InvalidBoolean, d.get(bool));
    d = .{ .bytes = &.{8} };
    try t.expectError(error.InvalidRecord, d.get(u3));
    d = .{ .bytes = &.{ 3, 0, 0, 0 } };
    try t.expectError(error.InvalidEnum, d.get(f.Role));
    d = .{ .bytes = &.{0} };
    try t.expectError(error.Truncated, d.get(u64));
}

test "causal role-local grammar rejects duplication, wrong role and open operation" {
    var c = try f.Cursor.init(header());
    const begin: f.Record = .{ .begin = .{ .key = .{ .role = .worker, .ordinal = 1 }, .args = .worker_one } };
    try c.accept(begin);
    try t.expectError(error.Incomplete, c.finish());
    try t.expectError(error.InvalidOrder, c.accept(begin));
    c = try f.Cursor.init(header());
    try t.expectError(error.InvalidRecord, c.accept(.{ .begin = .{ .key = .{ .role = .render, .ordinal = 1 }, .args = .worker_one } }));
    c = try f.Cursor.init(header());
    try c.accept(begin);
    try t.expectError(error.InvalidRecord, c.accept(.{ .end = .{ .key = .{ .role = .worker, .ordinal = 1 }, .result = .{ .ticked = .{ .processed = 0, .control_tick = 1, .frontier_tick_serial = 1 } } } }));
}

test "causal cursor rejects lost stale reordered producer evidence and incomplete terminal" {
    const h = header();
    var c = try f.Cursor.init(h);
    var event = std.mem.zeroes(f.frontier.Event);
    event.incarnation = 41;
    event.generation = 1;
    event.owner_identity = 43;
    event.interval_id = 13;
    event.sequence = 2;
    try t.expectError(error.InvalidOrder, c.accept(.{ .frontier = event }));
    c = try f.Cursor.init(h);
    event.sequence = 1;
    event.generation = 2;
    try t.expectError(error.StaleIdentity, c.accept(.{ .frontier = event }));
    c = try f.Cursor.init(h);
    event.generation = 1;
    try c.accept(.{ .frontier = event });
    try t.expectError(error.Incomplete, c.accept(terminals(h)[0]));
    c = try f.Cursor.init(h);
    var terminal = terminals(h)[0];
    terminal.frontier_terminal.last_error_code = 999;
    try t.expectError(error.UnsupportedOperation, c.accept(terminal));
}

test "causal page chain and structural EOF remain separate from write completion" {
    const h = header();
    var payload: [8192]u8 = undefined;
    var page: [f.page_bytes]u8 = undefined;
    var term_bytes: [f.terminal_bytes]u8 = undefined;
    var chain = try f.Chain.init(h);
    const data = try chain.encodePage(try closurePayload(h, &payload), 5, &page);
    var reader = try f.Reader.init(h);
    _ = try reader.acceptPage(data);
    try t.expectError(error.MissingTerminal, reader.finishEOF());
    const pcm = f.PcmAccumulator.init();
    const terminal = try chain.finish(pcm.finish());
    _ = try reader.acceptTerminal(try f.encodeTerminal(terminal, &term_bytes));
    try t.expect(std.meta.eql(terminal, try reader.finishEOF()));
    try t.expectEqual(@as(u64, f.header_bytes + data.len + f.terminal_bytes), terminal.file_bytes);
    try t.expectError(error.DuplicateTerminal, reader.acceptTerminal(&term_bytes));
}

test "causal page corrupt duplicate out-of-order truncated and byte limit rejection" {
    const h = header();
    var payload: [8192]u8 = undefined;
    var page: [f.page_bytes]u8 = undefined;
    var chain = try f.Chain.init(h);
    const data = try chain.encodePage(try closurePayload(h, &payload), 5, &page);
    var reader = try f.Reader.init(h);
    _ = try reader.acceptPage(data);
    try t.expectError(error.InvalidOrder, reader.acceptPage(data));
    reader = try f.Reader.init(h);
    try t.expectError(error.InvalidLength, reader.acceptPage(data[0 .. data.len - 1]));
    reader = try f.Reader.init(h);
    page[data.len - 1] ^= 1;
    try t.expectError(error.HashMismatch, reader.acceptPage(data));
    page[data.len - 1] ^= 1;
    reader = try f.Reader.init(h);
    page[8] = 1;
    try t.expectError(error.InvalidOrder, reader.acceptPage(data));
    var limited = h;
    limited.limits.file_bytes = f.header_bytes + f.terminal_bytes;
    chain = try f.Chain.init(limited);
    try t.expectError(error.ByteBudget, chain.encodePage(try closurePayload(limited, &payload), 5, &page));
}

test "causal configured finite parser and operation budgets fail closed" {
    var h = header();
    h.limits.parser_steps = 1;
    var c = try f.Cursor.init(h);
    try c.accept(terminals(h)[0]);
    try t.expectError(error.WorkBudget, c.accept(terminals(h)[1]));
    h = header();
    h.limits.operations_per_role = 1;
    c = try f.Cursor.init(h);
    try c.accept(.{ .begin = .{ .key = .{ .role = .worker, .ordinal = 1 }, .args = .worker_one } });
    try c.accept(.{ .end = .{ .key = .{ .role = .worker, .ordinal = 1 }, .result = .{ .worked = .{ .worked = false } } } });
    try t.expectError(error.EventBudget, c.accept(.{ .begin = .{ .key = .{ .role = .worker, .ordinal = 2 }, .args = .worker_one } }));
    h.limits.producer_events = 65_537;
    try t.expectError(error.InvalidLimits, h.validate());
}

test "causal PCM preserves signed zero infinity and exact NaN payload bits" {
    var accumulator = f.PcmAccumulator.init();
    const bits = [_]u32{ 0, 0x80000000, 0x7f800000, 0xff800000, 0x7fc12345, 0xffc54321 };
    var samples: [6]f32 = undefined;
    for (bits, &samples) |value, *sample| sample.* = @bitCast(value);
    const block = try accumulator.append(.{ .role = .render, .ordinal = 1 }, 3, 2, &samples);
    var independent = std.crypto.hash.sha2.Sha256.init(.{});
    independent.update("SME/causal-pcm-block/v1\x00");
    // Hand-written little-endian bytes, independent of the format encoder.
    independent.update(&.{ 0, 0, 0, 0, 0, 0, 0, 128, 0, 0, 128, 127, 0, 0, 128, 255, 69, 35, 193, 127, 33, 67, 197, 255 });
    var digest: f.Hash = undefined;
    independent.final(&digest);
    try t.expectEqual(digest, block.digest);
    try t.expectError(error.InvalidPcm, accumulator.append(.{ .role = .render, .ordinal = 1 }, 3, 2, &samples));
    samples[1] = 0;
    var altered = f.PcmAccumulator.init();
    _ = try altered.append(.{ .role = .render, .ordinal = 1 }, 3, 2, &samples);
    try t.expect(!f.equal(accumulator.finish().digest, altered.finish().digest));
}

test "causal PCM companion binds own terminal session identity and actual summary" {
    const h = header();
    var chain = try f.Chain.init(h);
    const pcm = f.PcmAccumulator.init();
    const terminal = try chain.finish(pcm.finish());
    const proof = try f.PcmProof.init(h, terminal);
    var bytes: [f.pcm_proof_bytes]u8 = undefined;
    try t.expect(std.meta.eql(proof, try f.decodePcmProof(try f.encodePcmProof(proof, &bytes))));
    try proof.requireBinding(h, terminal);
    var changed = h;
    changed.identity.seed += 1;
    try t.expectError(error.ProofBindingMismatch, proof.requireBinding(changed, terminal));
    var other = terminal;
    other.session.incarnation += 1;
    other.terminal_digest = try f.terminalDigest(other);
    try t.expectError(error.ProofBindingMismatch, proof.requireBinding(h, other));
    var summary = pcm.finish();
    summary.digest[0] ^= 1;
    try t.expectError(error.InvalidPcm, proof.requirePcm(summary));
    bytes[bytes.len - 1] ^= 1;
    try t.expectError(error.HashMismatch, f.decodePcmProof(&bytes));
}

test "causal declared byte and parser overruns are rejected before payload hashing" {
    const h = header();
    var payload: [8192]u8 = undefined;
    var page: [f.page_bytes]u8 = undefined;
    var chain = try f.Chain.init(h);
    const data = try chain.encodePage(try closurePayload(h, &payload), 5, &page);
    // Corrupt payload too: budget errors must win over the later digest check.
    page[data.len - 1] ^= 1;
    var limited = h;
    limited.limits.file_bytes = f.header_bytes + f.terminal_bytes;
    var reader = try f.Reader.init(limited);
    try t.expectError(error.ByteBudget, reader.acceptPage(data));
    limited = h;
    limited.limits.parser_steps = 3;
    reader = try f.Reader.init(limited);
    try t.expectError(error.WorkBudget, reader.acceptPage(data));
    chain = try f.Chain.init(limited);
    try t.expectError(error.WorkBudget, chain.encodePage(try closurePayload(limited, &payload), 5, &page));
}

fn renderBegin(ordinal: u64, frames: u32) f.Record {
    return .{ .begin = .{ .key = .{ .role = .render, .ordinal = ordinal }, .args = .{ .render = .{ .frames = frames, .channels = 2 } } } };
}
fn renderEnd(ordinal: u64, frames: u32) f.Record {
    return .{ .end = .{ .key = .{ .role = .render, .ordinal = ordinal }, .result = .{ .rendered = .{ .frame_begin = 0, .frame_end = frames, .call_sequence_begin = 0, .call_sequence_end = 2, .completed = true } } } };
}
fn consumedEnd(ordinal: u64, ranges: u16, publications: u32) f.Record {
    return .{ .stream_consumed_call_end = .{ .key = .{ .role = .render, .ordinal = ordinal }, .ranges = ranges, .publications = publications } };
}
fn pcmRecord(ordinal: u64, frames: u32) f.Record {
    return .{ .pcm = .{ .key = .{ .role = .render, .ordinal = ordinal }, .frames = frames, .channels = 2, .digest = @splat(1) } };
}

test "causal profile 5 bounds Render calls separately from owner quantum and PCM capacity" {
    const h = header();
    try t.expectEqual(@as(u32, 64), f.max_recordable_render_frames);
    try t.expectEqual(@as(u32, 4096), f.max_pcm_frames);
    try t.expectEqual(@as(u32, 256), h.identity.quantum_frames);
    try h.validate();
    var cursor = try f.Cursor.init(h);
    try cursor.accept(renderBegin(1, 64));
    try cursor.accept(renderEnd(1, 64));
    try cursor.accept(pcmRecord(1, 64));
    try cursor.accept(consumedEnd(1, 0, 0));
    for (terminals(h)) |terminal| try cursor.accept(terminal);
    try cursor.finish();

    // The page and terminal have freshly valid hashes and otherwise complete
    // framing. Neither the larger owner quantum nor valid digests admit these
    // unsupported calls as complete profile-5 evidence.
    for ([_]u32{ 65, 256 }) |frames| {
        var payload: [8192]u8 = undefined;
        var offset: usize = 0;
        for ([_]f.Record{ renderBegin(1, frames), renderEnd(1, frames), pcmRecord(1, frames) }) |record|
            offset += (try f.encodeRecord(record, payload[offset..])).len;
        for (terminals(h)) |record| offset += (try f.encodeRecord(record, payload[offset..])).len;
        var page: [f.page_bytes]u8 = undefined;
        var term_bytes: [f.terminal_bytes]u8 = undefined;
        var chain = try f.Chain.init(h);
        const data = try chain.encodePage(payload[0..offset], 8, &page);
        const terminal = try chain.finish(.{ .frames = frames, .calls = 1, .digest = @splat(1) });
        const encoded_terminal = try f.encodeTerminal(terminal, &term_bytes);
        var reader = try f.Reader.init(h);
        try t.expectError(error.InvalidRecord, reader.acceptPage(data));
        try t.expectError(error.Incomplete, reader.acceptTerminal(encoded_terminal));
        try t.expectError(error.Incomplete, reader.finishEOF());
    }
}

test "causal PCM binds exact successful Render key frames and channels" {
    const h = header();
    var cursor = try f.Cursor.init(h);
    try cursor.accept(renderBegin(1, 64));
    try cursor.accept(renderEnd(1, 64));
    try t.expectError(error.InvalidPcm, cursor.accept(pcmRecord(1, 1)));
    cursor = try f.Cursor.init(h);
    try cursor.accept(renderBegin(1, 64));
    try cursor.accept(renderEnd(1, 64));
    var wrong_channels = pcmRecord(1, 64);
    wrong_channels.pcm.channels = 1;
    try t.expectError(error.InvalidPcm, cursor.accept(wrong_channels));
    cursor = try f.Cursor.init(h);
    try cursor.accept(renderBegin(1, 64));
    try cursor.accept(renderEnd(1, 64));
    try t.expectError(error.InvalidPcm, cursor.accept(pcmRecord(2, 64)));
    cursor = try f.Cursor.init(h);
    try cursor.accept(renderBegin(1, 64));
    try cursor.accept(renderEnd(1, 64));
    // Unrelated producer records are permitted between this role's end and PCM.
    try cursor.accept(terminals(h)[0]);
    try cursor.accept(pcmRecord(1, 64));
    try cursor.accept(consumedEnd(1, 0, 0));
    for (terminals(h)[1..]) |terminal| try cursor.accept(terminal);
    try cursor.finish();
}

test "causal PCM cannot substitute failed Render or skip successful Render" {
    const h = header();
    var cursor = try f.Cursor.init(h);
    try cursor.accept(renderBegin(1, 64));
    try cursor.accept(.{ .end = .{ .key = .{ .role = .render, .ordinal = 1 }, .result = .{ .failed = .internal_failure } } });
    try t.expectError(error.InvalidPcm, cursor.accept(pcmRecord(1, 64)));
    cursor = try f.Cursor.init(h);
    try cursor.accept(renderBegin(1, 64));
    try cursor.accept(.{ .end = .{ .key = .{ .role = .render, .ordinal = 1 }, .result = .{ .failed = .internal_failure } } });
    try cursor.accept(renderBegin(2, 64));
    try cursor.accept(renderEnd(2, 64));
    try t.expectError(error.InvalidPcm, cursor.accept(pcmRecord(1, 64)));
    cursor = try f.Cursor.init(h);
    try cursor.accept(renderBegin(1, 64));
    try cursor.accept(renderEnd(1, 64));
    try t.expectError(error.InvalidPcm, cursor.accept(renderBegin(2, 64)));
    cursor = try f.Cursor.init(h);
    try cursor.accept(renderBegin(1, 64));
    try cursor.accept(renderEnd(1, 64));
    for (terminals(h)) |terminal| try cursor.accept(terminal);
    try t.expectError(error.InvalidPcm, cursor.finish());
}

test "causal manifest handle identity is nonzero and exact across peers" {
    var h = header();
    h.bindings.render_manifest.music_handle_incarnation = 0;
    try t.expectError(error.StaleIdentity, h.validate());
    h = header();
    h.bindings.readiness_manifest.music_handle_incarnation = 0;
    try t.expectError(error.StaleIdentity, h.validate());
    h = header();
    h.bindings.readiness_manifest.music_handle_incarnation += 1;
    try t.expectError(error.StaleIdentity, h.validate());
    h = header();
    h.bindings.render_manifest.music_handle_incarnation = 0;
    h.bindings.readiness_manifest.music_handle_incarnation = 0;
    try t.expectError(error.StaleIdentity, h.validate());
}

test "causal receipt checks every nested BankRef identity field" {
    const Receipt = @FieldType(f.OperationResult, "receipt");
    const good: Receipt = .{ .version = 1, .ticket = .{ .context = 37, .request_id = 1, .bank = .{ .context = 37, .handle = .{ .index = 0, .generation = 1 }, .asset_generation = 31 } }, .event = .{ .accepted = .{ .control_tick = 1, .render_frame = 0 } } };
    for (0..4) |field| {
        var bad = good.?;
        switch (field) {
            0 => bad.ticket.bank.context += 1,
            1 => bad.ticket.bank.handle.index += 1,
            2 => bad.ticket.bank.handle.generation += 1,
            3 => bad.ticket.bank.asset_generation += 1,
            else => unreachable,
        }
        var cursor = try f.Cursor.init(header());
        try cursor.accept(.{ .begin = .{ .key = .{ .role = .control, .ordinal = 1 }, .args = .poll_receipt } });
        try t.expectError(error.InvalidRecord, cursor.accept(.{ .end = .{ .key = .{ .role = .control, .ordinal = 1 }, .result = .{ .receipt = bad } } }));
    }
    var cursor = try f.Cursor.init(header());
    try cursor.accept(.{ .begin = .{ .key = .{ .role = .control, .ordinal = 1 }, .args = .poll_receipt } });
    try cursor.accept(.{ .end = .{ .key = .{ .role = .control, .ordinal = 1 }, .result = .{ .receipt = good } } });
}

test "Control-applied receipts decode structurally but remain outside causal profiles" {
    const key: f.OperationKey = .{ .role = .control, .ordinal = 1 };
    const record: f.Record = .{ .end = .{ .key = key, .result = .{ .receipt = .{
        .ticket = .{ .context = 37, .request_id = 1, .bank = .{ .context = 37, .handle = .{ .index = 0, .generation = 1 }, .asset_generation = 31 } },
        .event = .{ .terminal = .{ .control_applied = .{ .control_tick = 1, .render_frame = 64, .input_order = 2 } } },
    } } } };
    // The generic codec is structural; profile admission belongs to Cursor.
    var bytes: [f.max_record_bytes]u8 = undefined;
    const decoded = try f.decodeRecord(try f.encodeRecord(record, &bytes));
    try t.expectEqualDeep(record, decoded);
    for ([_]u16{ 1, 2 }) |rules| {
        var h = header();
        h.identity.rules_version = rules;
        var cursor = try f.Cursor.init(h);
        try cursor.accept(.{ .begin = .{ .key = key, .args = .poll_receipt } });
        try t.expectError(error.UnsupportedOperation, cursor.accept(decoded));
        try t.expect(cursor.failed);

        // Existing receipt admission is unchanged by the new exclusion.
        var existing = record;
        existing.end.result.receipt.?.event = .{ .terminal = .unchanged };
        cursor = try f.Cursor.init(h);
        try cursor.accept(.{ .begin = .{ .key = key, .args = .poll_receipt } });
        try cursor.accept(existing);
    }
}

test "causal scheduler publication has typed actual-release identity and Control binding" {
    const record: f.Record = .{ .scheduler_publication = .{ .key = .{ .role = .control, .ordinal = 1 }, .value = .{ .block = .{ .index = 2, .generation = 3 }, .batch_id = 5, .content_hash = @splat(7), .sequence = 11 } } };
    var bytes: [f.max_record_bytes]u8 = undefined;
    try t.expect(std.meta.eql(record, try f.decodeRecord(try f.encodeRecord(record, &bytes))));
    // Appended tag 14 leaves every existing wire tag unchanged.
    try t.expectEqualSlices(u8, &.{ 14, 0, 0, 0 }, bytes[4..8]);
    var cursor = try f.Cursor.init(header());
    try cursor.accept(.{ .begin = .{ .key = record.scheduler_publication.key, .args = .{ .tick = 1 } } });
    try cursor.accept(record);
    for (0..4) |field| {
        var bad = record;
        switch (field) {
            0 => bad.scheduler_publication.value.block.generation = 0,
            1 => bad.scheduler_publication.value.batch_id = 0,
            2 => bad.scheduler_publication.value.sequence = 0,
            3 => bad.scheduler_publication.value.content_hash = @splat(0),
            else => unreachable,
        }
        cursor = try f.Cursor.init(header());
        try cursor.accept(.{ .begin = .{ .key = record.scheduler_publication.key, .args = .{ .tick = 1 } } });
        try t.expectError(error.InvalidRecord, cursor.accept(bad));
    }
    cursor = try f.Cursor.init(header());
    var wrong_role = record;
    wrong_role.scheduler_publication.key.role = .worker;
    try t.expectError(error.InvalidRecord, cursor.accept(wrong_role));
    cursor = try f.Cursor.init(header());
    try cursor.accept(.{ .begin = .{ .key = record.scheduler_publication.key, .args = .poll_receipt } });
    try t.expectError(error.InvalidRecord, cursor.accept(record));
}

test "causal separate phase receipt validates token identities and poll kind" {
    var h = header();
    h.bindings.render_manifest.transport_epoch = 17;
    h.bindings.readiness_manifest.transport_epoch = 17;
    const key: f.OperationKey = .{ .role = .control, .ordinal = 1 };
    const begin: f.Record = .{ .begin = .{ .key = key, .args = .poll_phase_receipt } };
    const end: f.Record = .{ .end = .{ .key = key, .result = .{ .phase_receipt = .{ .token = .{ .context = @enumFromInt(37), .transport_epoch = @enumFromInt(17), .plan_id = @enumFromInt(2), .plan_epoch = @enumFromInt(3), .phase_id = @enumFromInt(4), .asset_generation = @enumFromInt(31) }, .outcome = .executed, .effective_frame = 256 } } } };
    var bytes: [f.max_record_bytes]u8 = undefined;
    try t.expect(std.meta.eql(begin, try f.decodeRecord(try f.encodeRecord(begin, &bytes))));
    try t.expect(std.meta.eql(end, try f.decodeRecord(try f.encodeRecord(end, &bytes))));
    var cursor = try f.Cursor.init(h);
    try cursor.accept(begin);
    try cursor.accept(end);
    for (0..4) |field| {
        var bad = end;
        switch (field) {
            0 => bad.end.result.phase_receipt.?.token.context = @enumFromInt(38),
            1 => bad.end.result.phase_receipt.?.token.asset_generation = @enumFromInt(32),
            2 => bad.end.result.phase_receipt.?.token.transport_epoch = @enumFromInt(18),
            3 => bad.end.result.phase_receipt.?.token.phase_id = @enumFromInt(0),
            else => unreachable,
        }
        cursor = try f.Cursor.init(h);
        try cursor.accept(begin);
        try t.expectError(error.InvalidRecord, cursor.accept(bad));
    }
    cursor = try f.Cursor.init(h);
    try cursor.accept(.{ .begin = .{ .key = key, .args = .poll_receipt } });
    try t.expectError(error.InvalidRecord, cursor.accept(end));
    cursor = try f.Cursor.init(h);
    try cursor.accept(begin);
    try cursor.accept(.{ .end = .{ .key = key, .result = .{ .phase_receipt = null } } });
}

test "causal scheduler progress binds Render keys independent of lane drain order" {
    const progress: f.Record = .{ .scheduler_progress = .{ .key = .{ .role = .render, .ordinal = 1 }, .value = .{ .site = .scheduler_receipt, .index = 0, .generation = 1, .value = 1, .frame = 0, .command_id = 2 } } };
    var bytes: [f.max_record_bytes]u8 = undefined;
    try t.expect(std.meta.eql(progress, try f.decodeRecord(try f.encodeRecord(progress, &bytes))));
    try t.expectEqualSlices(u8, &.{ 15, 0, 0, 0 }, bytes[4..8]);
    var cursor = try f.Cursor.init(header());
    try cursor.accept(progress); // its actual RenderCell can drain later
    try cursor.accept(renderBegin(1, 1));
    try cursor.accept(renderEnd(1, 1));
    try cursor.accept(pcmRecord(1, 1));
    try cursor.accept(consumedEnd(1, 0, 0));
    for (terminals(header())) |terminal| try cursor.accept(terminal);
    try cursor.finish();
    cursor = try f.Cursor.init(header());
    try cursor.accept(progress);
    for (terminals(header())) |terminal| try cursor.accept(terminal);
    try t.expectError(error.InvalidOrder, cursor.finish());
    for (0..3) |field| {
        var bad = progress;
        switch (field) {
            0 => bad.scheduler_progress.key.role = .control,
            1 => bad.scheduler_progress.key.ordinal = 0,
            2 => bad.scheduler_progress.key.ordinal = 65_537,
            else => unreachable,
        }
        cursor = try f.Cursor.init(header());
        try t.expectError(error.InvalidRecord, cursor.accept(bad));
    }
    var stale = progress;
    stale.scheduler_progress.value.generation = 0;
    cursor = try f.Cursor.init(header());
    try t.expectError(error.StaleIdentity, cursor.accept(stale));
}

test "causal scheduler progress enforces exact site-specific identity ranges" {
    const scheduler = @import("bugu_audio").runtime.scheduler;
    const Progress = @FieldType(@FieldType(f.Record, "scheduler_progress"), "value");
    const valid = [_]Progress{
        .{ .site = .scheduler_acquired, .index = 0, .generation = 1, .value = @intFromEnum(scheduler.State.acquired), .frame = 0 },
        .{ .site = .scheduler_phase, .index = 0, .generation = 1, .value = 1, .frame = 0 },
        .{ .site = .scheduler_receipt, .index = 0, .generation = 1, .value = 1, .frame = 0, .command_id = 2 },
        .{ .site = .scheduler_terminal, .index = 0, .generation = 1, .value = @intFromEnum(scheduler.State.terminal), .frame = 0 },
    };
    for (valid) |progress| {
        var cursor = try f.Cursor.init(header());
        try cursor.accept(.{ .scheduler_progress = .{ .key = .{ .role = .render, .ordinal = 1 }, .value = progress } });
        for (0..3) |field| {
            var bad = progress;
            switch (field) {
                0 => bad.index = if (bad.site == .scheduler_phase) scheduler.default_profile.plan_capacity else scheduler.block_capacity,
                1 => bad.value = 0,
                2 => bad.command_id = if (bad.site == .scheduler_receipt) 0 else 1,
                else => unreachable,
            }
            cursor = try f.Cursor.init(header());
            try t.expectError(error.InvalidRecord, cursor.accept(.{ .scheduler_progress = .{ .key = .{ .role = .render, .ordinal = 1 }, .value = bad } }));
        }
    }
    var bad = valid[1];
    bad.value = scheduler.default_profile.phases_per_plan + 1;
    var cursor = try f.Cursor.init(header());
    try t.expectError(error.InvalidRecord, cursor.accept(.{ .scheduler_progress = .{ .key = .{ .role = .render, .ordinal = 1 }, .value = bad } }));
    bad = valid[2];
    bad.value = scheduler.commands_per_block + 1;
    cursor = try f.Cursor.init(header());
    try t.expectError(error.InvalidRecord, cursor.accept(.{ .scheduler_progress = .{ .key = .{ .role = .render, .ordinal = 1 }, .value = bad } }));
}

test "causal group terminal records actual Render release identity in shared progress order" {
    const terminal: f.Record = .{ .group_terminal = .{ .key = .{ .role = .render, .ordinal = 1 }, .value = .{ .group = .{ .index = 0, .generation = 2 }, .bank_generation = 31, .reason = .stopped, .boundary_frame = 0, .last_sample_frame = null } } };
    var bytes: [f.max_record_bytes]u8 = undefined;
    try t.expect(std.meta.eql(terminal, try f.decodeRecord(try f.encodeRecord(terminal, &bytes))));
    try t.expectEqualSlices(u8, &.{ 16, 0, 0, 0 }, bytes[4..8]);
    var cursor = try f.Cursor.init(header());
    try cursor.accept(terminal); // no samples and boundary zero are representable
    try cursor.accept(renderBegin(1, 1));
    try cursor.accept(renderEnd(1, 1));
    try cursor.accept(pcmRecord(1, 1));
    try cursor.accept(consumedEnd(1, 0, 0));
    for (terminals(header())) |closed| try cursor.accept(closed);
    try cursor.finish();
    for (0..5) |field| {
        var bad = terminal;
        switch (field) {
            0 => bad.group_terminal.key.role = .worker,
            1 => bad.group_terminal.key.ordinal = 0,
            2 => bad.group_terminal.value.group.index = 64,
            3 => bad.group_terminal.value.last_sample_frame = 0,
            4 => bad.group_terminal.key.ordinal = 4097,
            else => unreachable,
        }
        cursor = try f.Cursor.init(header());
        try t.expectError(error.InvalidRecord, cursor.accept(bad));
    }
    for (0..2) |field| {
        var stale = terminal;
        if (field == 0) stale.group_terminal.value.group.generation = 0 else stale.group_terminal.value.bank_generation = 32;
        cursor = try f.Cursor.init(header());
        try t.expectError(error.StaleIdentity, cursor.accept(stale));
    }
    cursor = try f.Cursor.init(header());
    try cursor.accept(.{ .scheduler_progress = .{ .key = .{ .role = .render, .ordinal = 2 }, .value = .{ .site = .scheduler_receipt, .index = 0, .generation = 1, .value = 1, .frame = 0, .command_id = 2 } } });
    try t.expectError(error.InvalidRecord, cursor.accept(terminal));
}

test "causal 4096 operation cap is independent of unchanged 65536 producer events" {
    var limits: f.Limits = .{};
    try t.expectEqual(@as(u32, 4096), limits.operations_per_role);
    try t.expectEqual(@as(u32, 65_536), limits.producer_events);
    try limits.validate();
    limits.operations_per_role = 4097;
    try t.expectError(error.InvalidLimits, limits.validate());
    limits.operations_per_role = 4096;
    limits.producer_events = 65_537;
    try t.expectError(error.InvalidLimits, limits.validate());
    var cursor = try f.Cursor.init(header());
    for (1..4097) |ordinal| {
        const key: f.OperationKey = .{ .role = .worker, .ordinal = ordinal };
        try cursor.accept(.{ .begin = .{ .key = key, .args = .worker_one } });
        try cursor.accept(.{ .end = .{ .key = key, .result = .{ .worked = .{ .worked = false } } } });
    }
    try t.expectError(error.EventBudget, cursor.accept(.{ .begin = .{ .key = .{ .role = .worker, .ordinal = 4097 }, .args = .worker_one } }));
    var pcm = f.PcmAccumulator.init();
    try t.expectError(error.InvalidPcm, pcm.append(.{ .role = .render, .ordinal = 4097 }, 1, 2, &.{ 0, 0 }));
}

test "causal exclusion appended tag round trips all actual holder identities" {
    const facts = [_]f.ServiceExclusion{
        .{ .ticket = 1, .owner = .{ .worker = .{ .job = 0 } } },
        .{ .ticket = 2, .owner = .{ .stream_close = .{ .handle = .{ .index = 1, .generation = 3 }, .parent_attempt = 41 } } },
        .{ .ticket = 3, .owner = .{ .prepare_asset = .{ .sound_index = 0, .asset = 11, .encoded_hash = @splat(7) } } },
    };
    for (facts) |fact| {
        const key: f.OperationKey = .{ .role = if (fact.owner == .stream_close) .control else .worker, .ordinal = 1 };
        const record: f.Record = .{ .service_exclusion = .{ .key = key, .value = fact } };
        var bytes: [f.max_record_bytes]u8 = undefined;
        const decoded = try f.decodeRecord(try f.encodeRecord(record, &bytes));
        try t.expect(std.meta.eql(record, decoded));
        try t.expectEqualSlices(u8, &.{ 17, 0, 0, 0 }, bytes[4..8]);
        var cursor = try f.Cursor.init(header());
        try cursor.accept(.{ .begin = .{ .key = key, .args = if (key.role == .control) .{ .tick = 1 } else .worker_one } });
        try cursor.accept(decoded);
    }
    try t.expectEqual(@as(u16, 16), @intFromEnum(@as(std.meta.Tag(f.Record), .group_terminal)));
    var decoder: f.Decoder = .{ .bytes = &.{ 3, 0, 0, 0 } };
    try t.expectError(error.InvalidEnum, decoder.get(@FieldType(f.ServiceExclusion, "owner")));
}

test "causal exclusion cursor rejects malformed owner role and invocation" {
    const original: f.Record = .{ .service_exclusion = .{ .key = .{ .role = .control, .ordinal = 1 }, .value = .{ .ticket = 2, .owner = .{ .stream_close = .{ .handle = .{ .index = 1, .generation = 3 }, .parent_attempt = 41 } } } } };
    for (0..8) |mutation| {
        var record = original;
        var args: f.OperationArgs = .{ .tick = 1 };
        switch (mutation) {
            0 => record.service_exclusion.value.ticket = 0,
            1 => record.service_exclusion.key.role = .render,
            2 => record.service_exclusion.value.owner.stream_close.handle.generation = 0,
            3 => record.service_exclusion.value.owner.stream_close.parent_attempt = 0,
            4 => record.service_exclusion.value.owner = .{ .worker = .{ .job = 0 } },
            5 => record.service_exclusion.value.owner = .{ .prepare_asset = .{ .sound_index = 0, .asset = 11, .encoded_hash = @splat(7) } },
            6 => args = .poll_receipt,
            7 => args = .poll_phase_receipt,
            else => unreachable,
        }
        var cursor = try f.Cursor.init(header());
        try cursor.accept(.{ .begin = .{ .key = original.service_exclusion.key, .args = args } });
        if (mutation == 3) {
            // Service.close() is the real no-parent closeObserved(handle, 0).
            try cursor.accept(record);
        } else try t.expectError(error.InvalidRecord, cursor.accept(record));
    }
    var cursor = try f.Cursor.init(header());
    try t.expectError(error.InvalidOrder, cursor.accept(original));
    cursor = try f.Cursor.init(header());
    try cursor.accept(.{ .begin = .{ .key = original.service_exclusion.key, .args = .{ .tick = 1 } } });
    var foreign = original;
    foreign.service_exclusion.key.ordinal = 2;
    try t.expectError(error.InvalidOrder, cursor.accept(foreign));
    cursor = try f.Cursor.init(header());
    try cursor.accept(.{ .begin = .{ .key = original.service_exclusion.key, .args = .{ .tick = 1 } } });
    try cursor.accept(.{ .end = .{ .key = original.service_exclusion.key, .result = .{ .ticked = .{ .processed = 0, .control_tick = 1, .frontier_tick_serial = 1 } } } });
    try t.expectError(error.InvalidOrder, cursor.accept(original));
}

test "causal exclusion preparation requires actual asset identity and shares Worker host budget" {
    const original: f.Record = .{ .service_exclusion = .{ .key = .{ .role = .worker, .ordinal = 1 }, .value = .{ .ticket = 1, .owner = .{ .prepare_asset = .{ .sound_index = 0, .asset = 11, .encoded_hash = @splat(7) } } } } };
    for (0..3) |mutation| {
        var record = original;
        switch (mutation) {
            0 => record.service_exclusion.value.owner.prepare_asset.asset = 0,
            1 => record.service_exclusion.value.owner.prepare_asset.encoded_hash = @splat(0),
            2 => record.service_exclusion.value.owner = .{ .stream_close = .{ .handle = .{ .index = 1, .generation = 3 }, .parent_attempt = 41 } },
            else => unreachable,
        }
        var cursor = try f.Cursor.init(header());
        try cursor.accept(.{ .begin = .{ .key = original.service_exclusion.key, .args = .worker_one } });
        try t.expectError(error.InvalidRecord, cursor.accept(record));
    }
    var h = header();
    h.limits.producer_events = 1;
    var cursor = try f.Cursor.init(h);
    try cursor.accept(.{ .begin = .{ .key = original.service_exclusion.key, .args = .worker_one } });
    // At limit one, the real Worker begin uses the entire host-lane budget.
    // No exclusion fact has an additional independent allowance.
    try t.expectError(error.EventBudget, cursor.accept(original));
    try t.expectEqual(@as(u64, 1), cursor.worker_events);
    try t.expectEqual(@as(u64, 0), cursor.service_exclusion_facts);
    h.limits.producer_events = 2;
    cursor = try f.Cursor.init(h);
    try cursor.accept(.{ .begin = .{ .key = original.service_exclusion.key, .args = .worker_one } });
    try cursor.accept(original);
    var next = original;
    next.service_exclusion.value.ticket = 2;
    try t.expectError(error.EventBudget, cursor.accept(next));
}

fn controlHostRecords() [6]f.Record {
    const key: f.OperationKey = .{ .role = .control, .ordinal = 1 };
    return .{
        .{ .begin = .{ .key = key, .args = .{ .tick = 1 } } },
        .{ .input = .{ .key = key, .value = .{ .position = .{ .accepted_control_frame = 0, .control_tick = 1, .input_order = 1 }, .payload = .{ .request = .{ .request_id = 1, .producer = 1, .producer_order = 1, .context = 37, .payload = .stop_emergency } } } } },
        .{ .schedule = .{ .key = key, .value = .{ .event = .{ .kind = .planned, .context = 37, .transport_epoch = 1, .asset_generation = 31 } } } },
        .{ .scheduler_publication = .{ .key = key, .value = .{ .block = .{ .index = 2, .generation = 3 }, .batch_id = 5, .content_hash = @splat(7), .sequence = 11 } } },
        .{ .service_exclusion = .{ .key = key, .value = .{ .ticket = 2, .owner = .{ .stream_close = .{ .handle = .{ .index = 1, .generation = 3 }, .parent_attempt = 41 } } } } },
        .{ .end = .{ .key = key, .result = .{ .ticked = .{ .processed = 0, .control_tick = 1, .frontier_tick_serial = 1 } } } },
    };
}

fn workerHostRecords() [4]f.Record {
    const key: f.OperationKey = .{ .role = .worker, .ordinal = 1 };
    return .{
        .{ .begin = .{ .key = key, .args = .worker_one } },
        .{ .worker = .{ .key = key, .value = .{ .scan = .{ .index = 0, .state = .free } } } },
        .{ .service_exclusion = .{ .key = key, .value = .{ .ticket = 1, .owner = .{ .worker = .{ .job = 0 } } } } },
        .{ .end = .{ .key = key, .result = .{ .worked = .{ .worked = false } } } },
    };
}

test "causal host budgets count every real Control and Worker append at the exact boundary" {
    var h = header();
    h.limits.producer_events = 0;
    try t.expectError(error.InvalidLimits, f.Cursor.init(h));
    const control = controlHostRecords();
    const worker = workerHostRecords();
    const lanes = [_][]const f.Record{ &control, &worker };
    for (lanes, 0..) |lane, lane_index| {
        for (1..lane.len + 1) |limit| {
            h.limits.producer_events = @intCast(limit);
            var cursor = try f.Cursor.init(h);
            for (lane[0..limit]) |record| try cursor.accept(record);
            try t.expectEqual(@as(u64, limit), if (lane_index == 0) cursor.control_events else cursor.worker_events);
            try t.expectEqual(@as(u64, 0), if (lane_index == 0) cursor.worker_events else cursor.control_events);
            try t.expectEqual(@as(u64, limit), cursor.records);
            if (limit < lane.len) {
                try t.expectError(error.EventBudget, cursor.accept(lane[limit]));
            } else {
                const next: f.Record = .{ .begin = .{ .key = .{ .role = if (lane_index == 0) .control else .worker, .ordinal = 2 }, .args = if (lane_index == 0) .{ .tick = 1 } else .worker_one } };
                try t.expectError(error.EventBudget, cursor.accept(next));
            }
            try t.expectEqual(@as(u64, limit), if (lane_index == 0) cursor.control_events else cursor.worker_events);
            try t.expectEqual(@as(u64, limit), cursor.records);
            try t.expectError(error.Incomplete, cursor.finish());
        }
    }
}

test "causal host lanes have separate totals without an extra exclusion quota" {
    var h = header();
    h.limits.producer_events = 5;
    var cursor = try f.Cursor.init(h);
    const control = controlHostRecords();
    const worker = workerHostRecords();
    try cursor.accept(control[0]);
    try cursor.accept(worker[0]);
    for (0..3) |i| {
        var control_scope = control[4];
        control_scope.service_exclusion.value.ticket = 2 * i + 2;
        var worker_scope = worker[2];
        worker_scope.service_exclusion.value.ticket = 2 * i + 1;
        try cursor.accept(control_scope);
        try cursor.accept(worker_scope);
    }
    try cursor.accept(control[5]);
    try cursor.accept(worker[3]);
    try t.expectEqual(@as(u64, 5), cursor.control_events);
    try t.expectEqual(@as(u64, 5), cursor.worker_events);
    try t.expectEqual(@as(u64, 6), cursor.service_exclusion_facts);
    // Render records and Render progress keep their independent contracts.
    const render_key: f.OperationKey = .{ .role = .render, .ordinal = 1 };
    try cursor.accept(.{ .begin = .{ .key = render_key, .args = .{ .render = .{ .frames = 1, .channels = 2 } } } });
    try cursor.accept(.{ .scheduler_progress = .{ .key = render_key, .value = .{ .site = .scheduler_receipt, .index = 0, .generation = 1, .value = 1, .frame = 0, .command_id = 1 } } });
    try cursor.accept(.{ .end = .{ .key = render_key, .result = .{ .rendered = .{ .frame_begin = 0, .frame_end = 1, .call_sequence_begin = 0, .call_sequence_end = 2, .completed = true } } } });
    try cursor.accept(.{ .pcm = .{ .key = render_key, .frames = 1, .channels = 2, .digest = @splat(1) } });
    try t.expectEqual(@as(u64, 5), cursor.control_events);
    try t.expectEqual(@as(u64, 5), cursor.worker_events);
    try t.expectEqual(@as(u64, 1), cursor.progress_facts);
    // A readiness producer also retains its own five-event allowance.
    var readiness_record = try f.normalizeRecord(supplyRecord());
    for (1..6) |sequence| {
        readiness_record.readiness.sequence = sequence;
        try cursor.accept(readiness_record);
    }
    try t.expectEqual(@as(u64, 5), cursor.events[2]);
    readiness_record.readiness.sequence = 6;
    try t.expectError(error.EventBudget, cursor.accept(readiness_record));
}

test "causal full host lane preserves malformed exclusion errors before budget checking" {
    var h = header();
    h.limits.producer_events = 1;
    var cursor = try f.Cursor.init(h);
    const records = workerHostRecords();
    try cursor.accept(records[0]);
    var invalid = records[2];
    invalid.service_exclusion.value.ticket = 0;
    try t.expectError(error.InvalidRecord, cursor.accept(invalid));
    try t.expectEqual(@as(u64, 1), cursor.worker_events);
    try t.expectEqual(@as(u64, 0), cursor.service_exclusion_facts);
}

test "causal final source fact appends tag and charges original Control lane" {
    const h = header();
    for ([_]bool{ false, true }) |published| {
        const key: f.OperationKey = .{ .role = .control, .ordinal = 1 };
        const record: f.Record = .{ .group_source_final = .{ .key = key, .value = .{ .group = .{ .index = 2, .generation = 3 }, .bank_generation = h.identity.generation, .published = published } } };
        var bytes: [f.max_record_bytes]u8 = undefined;
        const decoded = try f.decodeRecord(try f.encodeRecord(record, &bytes));
        try t.expectEqualDeep(record, decoded);
        try t.expectEqualSlices(u8, &.{ 18, 0, 0, 0 }, bytes[4..8]);
        var cursor = try f.Cursor.init(h);
        try cursor.accept(.{ .begin = .{ .key = key, .args = .{ .tick = 1 } } });
        try cursor.accept(decoded);
        try t.expectEqual(@as(u64, 2), cursor.control_events);
    }
    try t.expectEqual(@as(u16, 17), @intFromEnum(@as(std.meta.Tag(f.Record), .service_exclusion)));
    var limited = h;
    limited.limits.producer_events = 1;
    var cursor = try f.Cursor.init(limited);
    const key: f.OperationKey = .{ .role = .control, .ordinal = 1 };
    try cursor.accept(.{ .begin = .{ .key = key, .args = .{ .tick = 1 } } });
    try t.expectError(error.EventBudget, cursor.accept(.{ .group_source_final = .{ .key = key, .value = .{ .group = .{ .index = 2, .generation = 3 }, .bank_generation = h.identity.generation, .published = false } } }));
}

test "causal final source fact rejects foreign roles operations and identities" {
    const h = header();
    const original: f.Record = .{ .group_source_final = .{ .key = .{ .role = .control, .ordinal = 1 }, .value = .{ .group = .{ .index = 2, .generation = 3 }, .bank_generation = h.identity.generation, .published = false } } };
    for (0..6) |mutation| {
        var record = original;
        var args: f.OperationArgs = .{ .tick = 1 };
        switch (mutation) {
            0 => record.group_source_final.key.role = .render,
            1 => record.group_source_final.value.group.generation = 0,
            2 => record.group_source_final.value.group.index = 65535,
            3 => record.group_source_final.value.bank_generation += 1,
            4 => args = .poll_receipt,
            5 => record.group_source_final.key.ordinal = 2,
            else => unreachable,
        }
        var cursor = try f.Cursor.init(h);
        try cursor.accept(.{ .begin = .{ .key = original.group_source_final.key, .args = args } });
        try t.expectError(if (mutation == 3) error.StaleIdentity else if (mutation == 5) error.InvalidOrder else error.InvalidRecord, cursor.accept(record));
    }
}

fn queuePush() f.Record {
    return .{ .group_event_queue = .{ .key = .{ .role = .render, .ordinal = 1 }, .epoch = 1, .observation = .{ .push = .{ .enabled = true, .head_before = 0, .tail_acquired = 0, .head_after = 1, .accepted = true } } } };
}
fn queuePop(present: bool) f.Record {
    return .{ .group_event_queue = .{ .key = .{ .role = .control, .ordinal = 1 }, .epoch = 1, .observation = .{ .pop = .{ .tail_before = 0, .head_acquired = @intFromBool(present), .tail_after = @intFromBool(present), .present = present } } } };
}

test "causal group queue tags are append only and preserve copied cursor fields" {
    const records = [_]f.Record{ queuePush(), queuePop(true), queuePop(false), .{ .group_event_queue_terminal = .{ .epoch = 1, .head = 1, .tail = 1 } } };
    var bytes: [256]u8 = undefined;
    for (records) |value| {
        const encoded = try f.encodeRecord(value, &bytes);
        try t.expectEqualDeep(value, try f.decodeRecord(encoded));
        try t.expectEqual(@as(u32, if (value == .group_event_queue) 19 else 20), std.mem.readInt(u32, encoded[4..8], .little));
    }
    try t.expectEqual(@as(u16, 18), @intFromEnum(std.meta.Tag(f.Record).group_source_final));
}

test "causal group queue terminal is mandatory and matches both real producer totals" {
    const h = header();
    var cursor = try f.Cursor.init(h);
    for (terminals(h)[0..4]) |value| try cursor.accept(value);
    try t.expectError(error.MissingTerminal, cursor.finish());
    try cursor.accept(terminals(h)[4]);
    try cursor.finish();
    try t.expectError(error.DuplicateTerminal, cursor.accept(terminals(h)[4]));

    cursor = try f.Cursor.init(h);
    const key: f.OperationKey = .{ .role = .control, .ordinal = 1 };
    try cursor.accept(.{ .begin = .{ .key = key, .args = .{ .tick = 1 } } });
    // Independent lanes may deliver the actual Control pop before publication.
    try cursor.accept(queuePop(true));
    try cursor.accept(.{ .end = .{ .key = key, .result = .{ .ticked = .{ .processed = 0, .control_tick = 1, .frontier_tick_serial = 1 } } } });
    try cursor.accept(queuePush());
    try cursor.accept(renderBegin(1, 64));
    try cursor.accept(renderEnd(1, 64));
    try cursor.accept(pcmRecord(1, 64));
    try cursor.accept(consumedEnd(1, 0, 0));
    for (terminals(h)[0..4]) |value| try cursor.accept(value);
    try t.expectError(error.Incomplete, cursor.accept(.{ .group_event_queue_terminal = .{ .epoch = 1, .head = 1, .tail = 0 } }));
}

test "causal group queue rejects malformed cursors epoch role and failed pushes" {
    for (0..8) |mutation| {
        var value = queuePush();
        switch (mutation) {
            0 => value.group_event_queue.epoch = 2,
            1 => value.group_event_queue.key.role = .worker,
            2 => value.group_event_queue.observation.push.head_before = null,
            3 => value.group_event_queue.observation.push.tail_acquired = 1,
            4 => value.group_event_queue.observation.push.head_after = 2,
            5 => value.group_event_queue.observation.push.head_before = std.math.maxInt(u64),
            6 => value.group_event_queue.observation.push.accepted = false,
            7 => value.group_event_queue.observation.push.enabled = false,
            else => unreachable,
        }
        var cursor = try f.Cursor.init(header());
        try t.expectError(if (mutation == 0) error.StaleIdentity else if (mutation >= 6) error.Incomplete else error.InvalidRecord, cursor.accept(value));
    }
    var cursor = try f.Cursor.init(header());
    try cursor.accept(queuePush());
    try t.expectError(error.InvalidRecord, cursor.accept(queuePush()));
    cursor = try f.Cursor.init(header());
    try t.expectError(error.InvalidOrder, cursor.accept(queuePop(false)));
}

test "causal group queue shares existing Control and Render progress budgets" {
    var h = header();
    h.limits.producer_events = 2;
    var cursor = try f.Cursor.init(h);
    try cursor.accept(.{ .begin = .{ .key = .{ .role = .control, .ordinal = 1 }, .args = .{ .tick = 1 } } });
    try cursor.accept(queuePop(false));
    try t.expectError(error.EventBudget, cursor.accept(queuePop(false)));
    h.limits.producer_events = 1;
    cursor = try f.Cursor.init(h);
    try cursor.accept(queuePush());
    try t.expectError(error.EventBudget, cursor.accept(.{ .scheduler_progress = .{ .key = .{ .role = .render, .ordinal = 1 }, .value = .{ .site = .scheduler_phase, .index = 0, .generation = 1, .value = 1, .frame = 0 } } }));
}

fn consumedRange(index: u16, generation: u64, first: u64, count: u32) f.Record {
    return .{ .stream_consumed_range = .{ .key = .{ .role = .render, .ordinal = 1 }, .index = index, .generation = generation, .first = first, .last = first + count - 1, .count = count } };
}

test "causal consumed ranges append tags and preserve actual releases independently of slot order" {
    const records = [_]f.Record{ consumedRange(47, 8, 100, 3), consumedRange(0, 9, 1, 2), consumedEnd(1, 2, 5) };
    var bytes: [256]u8 = undefined;
    var cursor = try f.Cursor.init(header());
    for (records) |record| {
        const encoded = try f.encodeRecord(record, &bytes);
        try t.expectEqualDeep(record, try f.decodeRecord(encoded));
        try t.expectEqual(@as(u32, if (record == .stream_consumed_range) 21 else 22), std.mem.readInt(u32, encoded[4..8], .little));
        try cursor.accept(record);
    }
    // Actual host Render framing may arrive after the independent progress lane.
    try cursor.accept(renderBegin(1, 64));
    try cursor.accept(renderEnd(1, 64));
    try cursor.accept(pcmRecord(1, 64));
    for (terminals(header())) |record| try cursor.accept(record);
    try cursor.finish();
}

test "causal consumed call closure is mandatory including zero touch and rejects duplicates" {
    var cursor = try f.Cursor.init(header());
    try cursor.accept(renderBegin(1, 64));
    try cursor.accept(renderEnd(1, 64));
    try cursor.accept(pcmRecord(1, 64));
    for (terminals(header())) |record| try cursor.accept(record);
    try t.expectError(error.MissingTerminal, cursor.finish());
    try cursor.accept(consumedEnd(1, 0, 0));
    try cursor.finish();
    try t.expectError(error.InvalidOrder, cursor.accept(consumedEnd(1, 0, 0)));
    cursor = try f.Cursor.init(header());
    try cursor.accept(consumedRange(0, 1, 1, 2));
    try t.expectError(error.InvalidOrder, cursor.accept(consumedEnd(1, 1, 1)));
    cursor = try f.Cursor.init(header());
    try cursor.accept(consumedRange(0, 1, 1, 2));
    try t.expectError(error.InvalidOrder, cursor.accept(consumedEnd(1, 0, 2)));
    cursor = try f.Cursor.init(header());
    try t.expectError(error.InvalidOrder, cursor.accept(consumedEnd(2, 0, 0)));
}

test "causal consumed ranges reject identity gaps duplicates malformed counts and late progress" {
    for (0..9) |mutation| {
        var value = consumedRange(0, 1, 1, 2);
        switch (mutation) {
            0 => value.stream_consumed_range.key.role = .worker,
            1 => value.stream_consumed_range.index = 48,
            2 => value.stream_consumed_range.generation = 0,
            3 => value.stream_consumed_range.first = 0,
            4 => value.stream_consumed_range.last = 0,
            5 => value.stream_consumed_range.count = 0,
            6 => value.stream_consumed_range.count = 65,
            7 => value.stream_consumed_range.last = std.math.maxInt(u64),
            8 => value.stream_consumed_range.key.ordinal = 2,
            else => unreachable,
        }
        var cursor = try f.Cursor.init(header());
        try t.expectError(error.InvalidRecord, cursor.accept(value));
    }
    var cursor = try f.Cursor.init(header());
    try cursor.accept(consumedRange(0, 1, 1, 2));
    try t.expectError(error.InvalidOrder, cursor.accept(consumedRange(0, 2, 1, 1)));
    cursor = try f.Cursor.init(header());
    try cursor.accept(consumedEnd(1, 0, 0));
    try t.expectError(error.InvalidOrder, cursor.accept(consumedRange(0, 1, 1, 1)));
    cursor = try f.Cursor.init(header());
    try cursor.accept(consumedEnd(1, 0, 0));
    try t.expectError(error.InvalidOrder, cursor.accept(queuePush()));
}

test "causal consumed ranges share existing progress total and per call budget" {
    var h = header();
    h.limits.producer_events = 1;
    var cursor = try f.Cursor.init(h);
    try cursor.accept(consumedRange(0, 1, 1, 64));
    try t.expectError(error.EventBudget, cursor.accept(consumedEnd(1, 1, 64)));
    cursor = try f.Cursor.init(header());
    const progress: f.Record = .{ .scheduler_progress = .{ .key = .{ .role = .render, .ordinal = 1 }, .value = .{ .site = .scheduler_phase, .index = 0, .generation = 1, .value = 1, .frame = 0 } } };
    for (0..f.max_render_progress_per_call - 1) |_| try cursor.accept(progress);
    try cursor.accept(consumedRange(0, 1, 1, 1));
    try t.expectError(error.EventBudget, cursor.accept(consumedEnd(1, 1, 1)));
}

test "rules two claim tag is append only and old header default stays one" {
    const old = [_]std.meta.Tag(f.Record){ .begin, .end, .input, .schedule, .worker, .frontier, .acceptance, .readiness, .render, .frontier_terminal, .acceptance_terminal, .readiness_terminal, .render_terminal, .pcm, .scheduler_publication, .scheduler_progress, .group_terminal, .service_exclusion, .group_source_final, .group_event_queue, .group_event_queue_terminal, .stream_consumed_range, .stream_consumed_call_end };
    for (old, 0..) |tag, index| try t.expectEqual(index, @intFromEnum(tag));
    try t.expectEqual(@as(u16, 23), @intFromEnum(@as(std.meta.Tag(f.Record), .service_claim)));
    var h = header();
    try t.expectEqual(@as(u16, 1), h.identity.rules_version);
    h.identity.rules_version = 2;
    try h.validate();
    h.identity.rules_version = 3;
    try t.expectError(error.UnknownVersion, h.validate());
    const attempts = [_]f.ServiceClaimAttempt{
        .{ .kind = .worker, .token = 6, .observed = 0 },
        .{ .kind = .{ .stream_close = .{ .handle = .{ .index = 1, .generation = 3 }, .parent_attempt = 41 } }, .token = 5, .observed = 6 },
        .{ .kind = .{ .prepare_asset = .{ .sound_index = 0, .asset = 11, .encoded_hash = @splat(7) } }, .token = 6, .observed = 0 },
    };
    for (attempts) |attempt| {
        const key: f.OperationKey = .{ .role = if (attempt.kind == .stream_close) .control else .worker, .ordinal = 1 };
        const record: f.Record = .{ .service_claim = .{ .key = key, .value = attempt } };
        var bytes: [f.max_record_bytes]u8 = undefined;
        try t.expectEqualDeep(record, try f.decodeRecord(try f.encodeRecord(record, &bytes)));
        try t.expectEqualSlices(u8, &.{ 23, 0, 0, 0 }, bytes[4..8]);
        try t.expectError(error.UnsupportedOperation, f.normalizeRecord(record));
        try t.expectEqualDeep(record, try f.normalizeRecordForRules(record, 2));
        var cursor = try f.Cursor.init(header());
        try cursor.accept(.{ .begin = .{ .key = key, .args = if (key.role == .control) .{ .tick = 1 } else .worker_one } });
        if (cursor.header.identity.rules_version == 2 and key.role == .control) try cursor.accept(.{ .service_release_observation = .{ .key = key, .token = 0, .after_claims = 0 } });
        try t.expectError(error.UnsupportedOperation, cursor.accept(record));
        h = header();
        h.identity.rules_version = 2;
        cursor = try f.Cursor.init(h);
        try cursor.accept(.{ .begin = .{ .key = key, .args = if (key.role == .control) .{ .tick = 1 } else .worker_one } });
        if (cursor.header.identity.rules_version == 2 and key.role == .control) try cursor.accept(.{ .service_release_observation = .{ .key = key, .token = 0, .after_claims = 0 } });
        try cursor.accept(record);
        try t.expectEqual(@as(u64, 1), cursor.service_claim_facts);
    }
}

fn busyStreamCloseRecord() f.Record {
    var record = supplyRecord();
    record.readiness.payload = .{ .stream_lifecycle = .{ .close = .{
        .parent_attempt = 41,
        .handle = .{ .index = 1, .generation = 3 },
        .worker_busy = true,
        .error_code = @intFromError(error.DrainPending),
    } } };
    return record;
}

test "rules two busy close keeps only the actual first CAS prefix" {
    const raw = busyStreamCloseRecord();
    try t.expectError(error.UnsupportedOperation, f.normalizeRecord(raw));
    const record = try f.normalizeRecordForRules(raw, 2);
    try t.expect(f.streamCloseBusy(record.readiness.payload.stream_lifecycle.close));
    var expected = raw;
    expected.readiness.payload.stream_lifecycle.close.error_code = f.observed_drain_pending;
    try t.expectEqualDeep(expected, record);
    var cursor = try f.Cursor.init(header());
    try t.expectError(error.UnsupportedOperation, cursor.accept(record));
    var h = header();
    h.identity.rules_version = 2;
    cursor = try f.Cursor.init(h);
    try cursor.accept(record);
    for (0..19) |mutation| {
        var bad = raw;
        const value = &bad.readiness.payload.stream_lifecycle.close;
        switch (mutation) {
            0 => value.worker_busy = null,
            1 => value.worker_busy = false,
            2 => value.validation.index_in_bounds = false,
            3 => value.validation.occupied = false,
            4 => value.validation.generation = 0,
            5 => value.pending_job_reached = true,
            6 => value.pending_job = 0,
            7 => value.visibility_refs = 0,
            8 => value.ring_references = 0,
            9 => value.guard = 0,
            10 => value.worker_idle_published = true,
            11 => value.stopped_published = true,
            12 => value.returned = true,
            13 => value.free_before = 0,
            14 => value.free_after = 0,
            15 => value.handle.generation = 0,
            16 => value.error_code = @intFromError(error.InvalidState),
            17 => value.validation.index_in_bounds = true,
            18 => value.validation.occupied = true,
            else => unreachable,
        }
        try t.expectError(error.UnsupportedOperation, f.normalizeRecordForRules(bad, 2));
    }
}

test "rules two claim tokens enforce role continuity failures and shared host quota" {
    var h = header();
    h.identity.rules_version = 2;
    const key: f.OperationKey = .{ .role = .control, .ordinal = 1 };
    const original: f.Record = .{ .service_claim = .{ .key = key, .value = .{ .kind = .{ .stream_close = .{ .handle = .{ .index = 1, .generation = 3 }, .parent_attempt = 41 } }, .token = 5, .observed = 6 } } };
    for ([_]u64{ 0, 1, 2, 4, 6, 7, 9 }) |token| {
        var cursor = try f.Cursor.init(h);
        try cursor.accept(.{ .begin = .{ .key = key, .args = .{ .tick = 1 } } });
        try cursor.accept(.{ .service_release_observation = .{ .key = key, .token = 0, .after_claims = 0 } });
        var bad = original;
        bad.service_claim.value.token = token;
        try t.expectError(if (token == 9) error.InvalidOrder else error.InvalidRecord, cursor.accept(bad));
    }
    for ([_]u64{ 1, 2, 3, 4, 5, 7 }) |observed| {
        var cursor = try f.Cursor.init(h);
        try cursor.accept(.{ .begin = .{ .key = key, .args = .{ .tick = 1 } } });
        try cursor.accept(.{ .service_release_observation = .{ .key = key, .token = 0, .after_claims = 0 } });
        var bad = original;
        bad.service_claim.value.observed = observed;
        try t.expectError(error.InvalidRecord, cursor.accept(bad));
    }
    var cursor = try f.Cursor.init(h);
    try cursor.accept(.{ .begin = .{ .key = key, .args = .{ .tick = 1 } } });
    try cursor.accept(.{ .service_release_observation = .{ .key = key, .token = 0, .after_claims = 0 } });
    try cursor.accept(original);
    var next = original;
    next.service_claim.value.token = 9;
    next.service_claim.value.observed = 0;
    try cursor.accept(next);
    try t.expectEqual(@as(u64, 2), cursor.service_claim_ordinals[0]);
    try t.expectEqual(@as(u64, 4), cursor.control_events);
    try t.expectError(error.InvalidOrder, cursor.accept(next));
    h.limits.producer_events = 2;
    cursor = try f.Cursor.init(h);
    try cursor.accept(.{ .begin = .{ .key = key, .args = .{ .tick = 1 } } });
    try cursor.accept(.{ .service_release_observation = .{ .key = key, .token = 0, .after_claims = 0 } });
    try t.expectError(error.EventBudget, cursor.accept(original));
    try t.expectEqual(@as(u64, 0), cursor.service_claim_facts);
}

test "release progress tags append without changing claims and remain rules-two-only" {
    const records = [_]f.Record{
        .{ .service_worker_release = .{ .key = .{ .role = .worker, .ordinal = 1 }, .value = .{ .token = 6, .ticket = 1 } } },
        .{ .service_release_observation = .{ .key = .{ .role = .control, .ordinal = 1 }, .token = 6, .after_claims = 0 } },
    };
    try t.expectEqual(@as(u16, 23), @intFromEnum(@as(std.meta.Tag(f.Record), .service_claim)));
    for (records, 24..) |record, tag| {
        var bytes: [f.max_record_bytes]u8 = undefined;
        const decoded = try f.decodeRecord(try f.encodeRecord(record, &bytes));
        try t.expectEqualDeep(record, decoded);
        try t.expectEqual(@as(u8, @intCast(tag)), bytes[4]);
        try t.expectError(error.UnsupportedOperation, f.normalizeRecord(record));
        try t.expectEqualDeep(record, try f.normalizeRecordForRules(record, 2));
        var h = header();
        h.identity.rules_version = 2;
        var cursor = try f.Cursor.init(h);
        const key = if (record == .service_worker_release) record.service_worker_release.key else record.service_release_observation.key;
        try cursor.accept(.{ .begin = .{ .key = key, .args = if (key.role == .worker) .worker_one else .{ .tick = 1 } } });
        if (key.role == .worker) try cursor.accept(.{ .service_claim = .{ .key = key, .value = .{ .kind = .worker, .token = 6, .observed = 0 } } });
        try cursor.accept(record);
        try t.expectError(error.InvalidOrder, cursor.accept(record));
    }
}

test "release progress cursor requires every actual tick read and successful Worker publication" {
    var h = header();
    h.identity.rules_version = 2;
    for ([_]f.Role{ .control, .worker }) |role| {
        const key: f.OperationKey = .{ .role = role, .ordinal = 1 };
        var cursor = try f.Cursor.init(h);
        try cursor.accept(.{ .begin = .{ .key = key, .args = if (role == .worker) .worker_one else .{ .tick = 1 } } });
        try t.expectError(error.InvalidOrder, cursor.accept(.{ .end = .{ .key = key, .result = if (role == .worker) .{ .worked = .{ .worked = false } } else .{ .ticked = .{ .processed = 0, .control_tick = 1, .frontier_tick_serial = 1 } } } }));
    }
    const key: f.OperationKey = .{ .role = .control, .ordinal = 1 };
    for ([_]u64{ 1, 2, 5, 7, std.math.maxInt(u64) }) |token| {
        var cursor = try f.Cursor.init(h);
        try cursor.accept(.{ .begin = .{ .key = key, .args = .{ .tick = 1 } } });
        try t.expectError(error.InvalidRecord, cursor.accept(.{ .service_release_observation = .{ .key = key, .token = token, .after_claims = 0 } }));
    }
    var cursor = try f.Cursor.init(h);
    try cursor.accept(.{ .begin = .{ .key = key, .args = .{ .tick = 1 } } });
    try t.expectError(error.InvalidOrder, cursor.accept(.{ .service_release_observation = .{ .key = key, .token = 0, .after_claims = 1 } }));
}

test "release observation must precede same-tick Control claims" {
    var h = header();
    h.identity.rules_version = 2;
    const key: f.OperationKey = .{ .role = .control, .ordinal = 1 };
    const claim: f.Record = .{ .service_claim = .{ .key = key, .value = .{ .kind = .{ .stream_close = .{ .handle = .{ .index = 1, .generation = 3 }, .parent_attempt = 41 } }, .token = 5, .observed = 6 } } };
    var cursor = try f.Cursor.init(h);
    try cursor.accept(.{ .begin = .{ .key = key, .args = .{ .tick = 1 } } });
    try t.expectError(error.InvalidOrder, cursor.accept(claim));
    try t.expectEqual(@as(u64, 0), cursor.service_claim_ordinals[@intFromEnum(f.Role.control)]);
    cursor = try f.Cursor.init(h);
    try cursor.accept(.{ .begin = .{ .key = key, .args = .{ .tick = 1 } } });
    try cursor.accept(.{ .service_release_observation = .{ .key = key, .token = 0, .after_claims = 0 } });
    try cursor.accept(claim);
    // Moving the read after this tick's claim and inflating its prefix cannot
    // create a second checkpoint or replace the genuine tick-start acquire.
    try t.expectError(error.InvalidOrder, cursor.accept(.{ .service_release_observation = .{ .key = key, .token = 6, .after_claims = 1 } }));
}

test "causal named resource profiles keep the default and local tables at 256" {
    try t.expectEqual(@as(u32, 256), f.max_dependencies);
    try t.expectEqual(@as(u32, 256), f.default_pending_dependencies);
    try t.expectEqual(@as(u32, 256), (f.Limits{}).pending_dependencies);
    try t.expectEqual(@as(u32, 256), (try f.Limits.forResourceProfile(.baseline256)).pending_dependencies);
    for ([_]u32{ 1, 128, 256 }) |pending| {
        const limits: f.Limits = .{ .pending_dependencies = pending };
        try limits.validate();
        try t.expectEqual(@as(u16, 5), try f.recordingProfileForLimits(limits));
    }
    for ([_]u32{ 0, 257, 352, 543, 545 }) |pending| {
        const limits: f.Limits = .{ .pending_dependencies = pending };
        try t.expectError(error.InvalidLimits, limits.validate());
        try t.expectError(error.InvalidLimits, f.recordingProfileForLimits(limits));
    }
    if (f.compiled_resource_profile == .partitioned544) {
        try t.expectEqual(@as(u32, 544), f.supported_pending_dependencies);
        const limits = try f.Limits.forResourceProfile(.partitioned544);
        try t.expectEqual(@as(u32, 544), limits.pending_dependencies);
        try t.expectEqual(@as(u16, 6), try f.recordingProfileForLimits(limits));
    } else {
        try t.expectEqual(@as(u32, 256), f.supported_pending_dependencies);
        try t.expectError(error.InvalidLimits, f.Limits.forResourceProfile(.partitioned544));
    }
}

test "causal profile 6 binds only the named extended resource contract" {
    var h = header();
    var bytes: [f.header_bytes]u8 = undefined;
    const baseline = try f.encodeHeader(h, &bytes);
    try t.expectEqualSlices(u8, "SMECAU01\x01\x00\x05\x00", baseline[0..12]);
    try t.expectEqual(@as(usize, f.header_bytes), baseline.len);
    h.recording_profile = 6;
    h.limits.pending_dependencies = 544;
    h.identity.rules_version = 2;
    if (f.compiled_resource_profile == .baseline256) {
        // Exercise the real decoder with independently encoded new-profile
        // bytes. This is the current baseline artifact, not an old-binary shim.
        var encoder: f.Encoder = .{ .bytes = &bytes };
        try encoder.put(h);
        try t.expectEqual(@as(usize, f.header_bytes), encoder.offset);
        try t.expectError(error.UnknownVersion, f.decodeHeader(&bytes));
        try t.expectError(error.UnknownVersion, h.validate());
    } else {
        const extended = try f.encodeHeader(h, &bytes);
        try t.expectEqualSlices(u8, "SMECAU01\x01\x00\x06\x00", extended[0..12]);
        try t.expectEqual(@as(usize, f.header_bytes), extended.len);
        try t.expect(std.meta.eql(h, try f.decodeHeader(extended)));
        var bad = h;
        bad.recording_profile = 5;
        try t.expectError(error.InvalidLimits, bad.validate());
        bad = h;
        bad.limits.pending_dependencies = 256;
        try t.expectError(error.InvalidLimits, bad.validate());
    }
    h.recording_profile = 7;
    try t.expectError(error.UnknownVersion, h.validate());
}

test "causal extended resource contract remains bound into PCM proof" {
    if (f.compiled_resource_profile != .partitioned544) return;
    var h = header();
    h.limits = try f.Limits.forResourceProfile(.partitioned544);
    h.recording_profile = try f.recordingProfileForLimits(h.limits);
    h.identity.rules_version = 2;
    var chain = try f.Chain.init(h);
    const pcm = f.PcmAccumulator.init();
    const terminal = try chain.finish(pcm.finish());
    const proof = try f.PcmProof.init(h, terminal);
    try proof.requireBinding(h, terminal);
    var baseline = h;
    baseline.limits = try f.Limits.forResourceProfile(.baseline256);
    baseline.recording_profile = try f.recordingProfileForLimits(baseline.limits);
    try baseline.validate();
    try t.expectError(error.ProofBindingMismatch, proof.requireBinding(baseline, terminal));
}

test "causal resource artifact reuses canonical engine types and reports actual storage bytes" {
    const music = @import("music");
    const recording = music.CausalRecordingV1;
    const replay = music.CausalReplayV1;
    try t.expect(f.Header == music.CausalRecordingFormatV1.Header);
    try t.expect(f.Header == @import("bugu_audio").music.CausalRecordingV1.Format.Header);
    try t.expect(f.Header == replay.format.Header);
    if (@import("builtin").cpu.arch == .x86_64 and f.compiled_resource_profile == .baseline256) {
        // Measured on the frozen 996c baseline, before partitioned metadata.
        // In particular, a zero-length metadata field must not add padding.
        try t.expectEqual(@as(usize, 14_719_176), @sizeOf(recording.Validation.Validator));
        try t.expectEqual(@as(usize, 69_736), @sizeOf(recording.Validation.Dependencies));
        try t.expectEqual(@as(usize, 120_840), @sizeOf(recording.Validation.JobCuts));
    }
    std.debug.print("causal resource artifact={s}: default_pending={d}, supported_pending={d}, local_table={d}; Validator={d}, RecordingStorage={d}, ReplayStorage={d}\n", .{
        @tagName(f.compiled_resource_profile),
        f.default_pending_dependencies,
        f.supported_pending_dependencies,
        f.max_dependencies,
        @sizeOf(recording.Validation.Validator),
        @sizeOf(recording.Storage),
        @sizeOf(replay.Storage),
    });
}
